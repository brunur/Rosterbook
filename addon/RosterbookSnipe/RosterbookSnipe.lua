--[[
  RosterBook Snipe — buys underpriced auction house listings live.

  Adds a tab to the real Auction House window via LibAHTab (shipped with
  Auctionator for exactly this — no Auctionator internals are touched).

  The list is only ever what's actually for sale on the auction house — never
  what's sitting in your own bags/bank, which belongs to the Opportunities
  ("Deals") tab instead. It's empty until you run a full scan (the Scan
  button): pages through every item on sale via
  C_AuctionHouse.SendBrowseQuery/RequestMoreBrowseResults, loads each one's
  vendor sell price, and ranks every one of them by profit (AH price vs.
  vendor sell price) — every item's numbers get shown, not only the ones
  already worth buying. Items appear as soon as each is priced, not after the
  whole scan finishes: most common items already have a cached vendor price
  (shown within the first page or two), and only the rest wait on a
  background load, which keeps running (and keeps the list growing) even
  after the browse paging itself is done. A watchdog re-requests a page that
  never arrives (a dropped request, not reported by any event) and gives up
  after 30s of true silence, so a scan can't just quietly stall forever —
  the single biggest thing that made one feel slow before this existed.

  A bought item always arrives by mail, so every successful purchase is
  marked the moment it happens and sold automatically the next time any
  vendor window opens, once it's actually landed in the bags (see "Selling
  what Snipe bought", below) — no need to separately watch the mailbox.

  Either way, actually buying re-checks the live, authoritative listing right
  before a purchase (C_AuctionHouse.SendSearchQuery for that one item) — a
  browse scan's price is a moment-old summary, not something to buy against
  directly. That live check needs its own click: Blizzard only treats a
  purchase call as a real hardware event when it's the very next thing that
  happens after the click that started it, so a row's button checks on its
  first click and buys on the next once the live result is in. "Buy top deal"
  does the same thing, just always aimed at the current best-ranked item
  that still has something to buy — repeatedly pressing it works down the
  ranked list without hunting for rows, it just needs one extra press the
  first time it reaches a given item.

  Every purchase call (PlaceBid / StartCommoditiesPurchase /
  ConfirmCommoditiesPurchase) requires a real hardware event and is only ever
  called from a button's OnClick, fired before any of our own bookkeeping —
  Blizzard protects these calls (and other add-ons on this exact client have
  been seen rejecting a purchase call that arrived a tick too late), so the
  Blizzard API call always comes first in Buy_OnClick/Confirm_OnClick below.
]]

local ADDON = ...

local GetItemInfoCompat = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local RequestLoadItemData = (C_Item and C_Item.RequestLoadItemDataByID) or function() end

-- How far under the known value (vendor sell, disenchant mats, or a scan's
-- loaded vendor price) a listing has to be to count as buyable. The scan
-- list itself ranks by raw profit (price vs. value) with no cutoff at all —
-- this only has to allow for a browse summary's price being a moment stale
-- by the time of the live re-check, not reject anything actually profitable.
-- A steep discount requirement here (there used to be one, 40% under value)
-- made the list's own top-ranked "best profit" items come back empty when
-- checked, since most real deals are only a little under vendor value, not
-- drastically so. Fixed for now; a settings UI is a fast-follow.
local MARGIN = 0.97

local GREY = "|cff999999"

local function GetSellPrice(itemId)
  local sellPrice = select(11, GetItemInfoCompat(itemId))
  return sellPrice
end

local function FormatMoney(copper)
  copper = math.floor((copper or 0) + 0.5)
  local g, s, c = math.floor(copper / 10000), math.floor((copper % 10000) / 100), copper % 100
  if g > 0 then return ("%dg %ds %dc"):format(g, s, c) end
  if s > 0 then return ("%ds %dc"):format(s, c) end
  return ("%dc"):format(c)
end

-- ---------------------------------------------------------------------------
-- Candidate list — filled from a full scan's results (see below). Empty
-- until the player runs one.
-- ---------------------------------------------------------------------------

local candidates = {} -- itemId -> row state
local order = {}       -- itemIds, display order
local Refresh -- forward-declared; defined in the UI section below

-- Forward-declared (real definitions are in the scan section below): a live
-- search has to know whether a full scan is currently paging, so it can
-- skip waiting on the shared throttle gate instead of losing every race to
-- the scan's own page requests (see Research()'s Send() below).
local SCAN_RUNNING = "running"
local scanState

local function NewCandidate(itemId, name, icon, quality, value)
  return {
    itemId = itemId,
    name = name,
    icon = icon,
    quality = quality,
    value = value,  -- best known worth: vendor sell price, or disenchant mat value
    state = "idle", -- idle -> searching -> ready/empty -> quoting -> confirm -> purchasing
    kind = nil,     -- "commodity" or "item", known once a live search result comes back
    units = 0,      -- commodity: total qualifying quantity. item: number of qualifying lots
    unitPrice = nil,
    lots = nil,     -- item-only: { { auctionID, price }, ... } cheapest first
    searchToken = 0, -- bumped on every Research() call; a stale timeout checks this to no-op
  }
end

-- ---------------------------------------------------------------------------
-- Live per-item re-check — what a row's first click (or "Buy top deal"'s
-- first press on a fresh item) actually does, right before a purchase.
-- ITEM_SEARCH_RESULTS_UPDATED / COMMODITY_SEARCH_RESULTS_UPDATED aren't
-- guaranteed to fire for every SendSearchQuery (the same gap the reference
-- sniping add-on's own Buy flow has a timeout for) — without one, a dropped
-- reply left a row stuck on "checking..." forever, its button disabled,
-- with no way to try again short of leaving and reopening the tab.
-- ---------------------------------------------------------------------------

local SEARCH_TIMEOUT = 5
local MAX_SEARCH_ATTEMPTS = 3

local function Research(itemId, attempt)
  local c = candidates[itemId]
  if not c then return end
  attempt = attempt or 1
  c.state = "searching"
  c.searchToken = c.searchToken + 1
  local token = c.searchToken

  local function Send()
    if c.searchToken ~= token then return end -- superseded by a newer Research() call
    -- While a full scan is paging, it re-requests the next page the instant
    -- the throttle frees up — so waiting here for IsThrottledMessageSystemReady()
    -- loses that race almost every time, and a live check (so buying) never
    -- got to run until the scan finished. The client queues a message sent
    -- while throttled and sends it as soon as a slot opens on its own, so
    -- there's nothing to gain by waiting for one locally — just send it, the
    -- same fix the reference sniping add-on's own Buy flow uses.
    if not C_AuctionHouse.IsThrottledMessageSystemReady() and scanState ~= SCAN_RUNNING then
      C_Timer.After(0.25, Send)
      return
    end
    c.resend = Send -- AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED below calls this to resend at once
    -- One call covers both kinds: the client itself decides whether to answer
    -- with ITEM_SEARCH_RESULTS_UPDATED or COMMODITY_SEARCH_RESULTS_UPDATED,
    -- based on the item itself — confirmed against Auctionator's own
    -- SendSearchQueryByItemKey wrapper, which never calls
    -- SendCommoditySearchQuery either. An earlier version of this file guessed
    -- otherwise (routing commodities through SendCommoditySearchQuery) and
    -- that was itself the bug: it never got a commodity to answer at all.
    C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(itemId), {}, true) -- separateOwnerItems
    C_Timer.After(SEARCH_TIMEOUT, function()
      if c.searchToken ~= token or c.state ~= "searching" then return end -- already answered
      if attempt < MAX_SEARCH_ATTEMPTS then
        Research(itemId, attempt + 1)
      else
        c.state = "empty"
        Refresh()
      end
    end)
  end
  Send()
end

-- ---------------------------------------------------------------------------
-- Reading live per-item search results
-- ---------------------------------------------------------------------------

local function ReadCommodity(c)
  local units, cost, worth = 0, 0, c.value
  local cheapest
  -- Capped to what's actually affordable: a cheap, heavily-stocked commodity
  -- (herbs, ore, cloth) can have thousands of units under margin, and buying
  -- every one of them quotes a total well past current gold. Without this
  -- cap, StartCommoditiesPurchase always quoted more than GetMoney(), so
  -- COMMODITY_PRICE_UPDATED's own budget check (below) silently cancelled
  -- the purchase every time — "Buy top deal" looked like it did nothing.
  local budget = GetMoney()
  local n = C_AuctionHouse.GetNumCommoditySearchResults(c.itemId)
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(c.itemId, i)
    if r and not r.containsOwnerItem then
      cheapest = cheapest or r.unitPrice
      if r.unitPrice <= worth * MARGIN then
        local affordable = math.min(r.quantity, math.floor((budget - cost) / r.unitPrice))
        if affordable <= 0 then break end
        units = units + affordable
        cost = cost + affordable * r.unitPrice
        if affordable < r.quantity then break end -- ran out of budget partway through this row
      else
        break -- sorted cheapest-first; nothing further qualifies
      end
    end
  end
  c.kind, c.units, c.unitPrice, c.lots = "commodity", units, cheapest, nil
  c.state = units > 0 and "ready" or "empty"
end

local function ReadItemLots(c)
  local key = C_AuctionHouse.MakeItemKey(c.itemId)
  local lots = {}
  local n = C_AuctionHouse.GetNumItemSearchResults(key)
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(key, i)
    if r and r.auctionID and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem
      and r.buyoutAmount <= c.value * MARGIN then
      lots[#lots + 1] = { auctionID = r.auctionID, price = r.buyoutAmount, quantity = r.quantity or 1 }
    end
  end
  table.sort(lots, function(a, b) return a.price < b.price end)
  c.kind, c.lots, c.units, c.unitPrice = "item", lots, #lots, lots[1] and lots[1].price
  c.state = #lots > 0 and "ready" or "empty"
end

-- ---------------------------------------------------------------------------
-- Selling what Snipe bought — a bought item always arrives by mail, so it's
-- marked the moment a purchase actually succeeds and sold automatically the
-- next time any vendor window opens, once it's really in the bags. Marks
-- persist in SavedVariables since mail can take a moment to land. No
-- stack-splitting (the reference sniping add-on's own big feature here): if
-- a bought item merges into a bigger stack you already partly owned, it's
-- left marked rather than risk selling your own copies — sold next time it's
-- the whole stack.
-- ---------------------------------------------------------------------------

RosterbookSnipeDB = RosterbookSnipeDB or {}

local function CharacterKey()
  return (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?")
end

local function MarkedItems()
  RosterbookSnipeDB.toSell = RosterbookSnipeDB.toSell or {}
  local key = CharacterKey()
  RosterbookSnipeDB.toSell[key] = RosterbookSnipeDB.toSell[key] or {}
  return RosterbookSnipeDB.toSell[key]
end

local function MarkForSale(itemId, quantity)
  if not (itemId and quantity and quantity > 0) then return end
  local marked = MarkedItems()
  marked[itemId] = (marked[itemId] or 0) + quantity
end

local function UnmarkForSale(itemId, quantity)
  local marked = MarkedItems()
  if marked[itemId] then
    marked[itemId] = marked[itemId] - quantity
    if marked[itemId] <= 0 then marked[itemId] = nil end
  end
end

-- An item with a vendor price that the vendor still refuses (some reagents
-- do this) stops being retried, on every character.
local function VendorRefuses(itemId)
  return RosterbookSnipeDB.noVendor and RosterbookSnipeDB.noVendor[itemId] == true
end

local function ForgetVendorRefusal(itemId)
  MarkedItems()[itemId] = nil
  RosterbookSnipeDB.noVendor = RosterbookSnipeDB.noVendor or {}
  RosterbookSnipeDB.noVendor[itemId] = true
end

local SELL_BATCH = 8
local SELL_INTERVAL = 0.2
local merchantOpen = false
local merchantSelling = false

-- The next bag slot worth selling: bag, slot, itemID, count, hasNoValue.
local function NextMarkedSlot(marked)
  for bag = 0, (NUM_BAG_SLOTS or 4) do
    for slot = 1, (C_Container.GetContainerNumSlots(bag) or 0) do
      local info = C_Container.GetContainerItemInfo(bag, slot)
      local left = info and info.itemID and marked[info.itemID]
      if left and left > 0 and not info.isLocked and not VendorRefuses(info.itemID) then
        if info.hasNoValue then
          return bag, slot, info.itemID, info.stackCount, true
        elseif info.stackCount <= left then
          return bag, slot, info.itemID, info.stackCount, false
        end
      end
    end
  end
end

local function SellMarkedItems()
  if merchantSelling then return end
  if next(MarkedItems()) == nil then return end
  merchantSelling = true
  local sold, earned = 0, 0

  local function Step()
    local progressed = false
    for _ = 1, SELL_BATCH do
      if not merchantOpen then break end
      local bag, slot, itemId, count, hasNoValue = NextMarkedSlot(MarkedItems())
      if not bag then break end
      progressed = true
      if hasNoValue then
        ForgetVendorRefusal(itemId)
      else
        C_Container.UseContainerItem(bag, slot) -- at an open merchant, this sells the stack
        earned = earned + (GetSellPrice(itemId) or 0) * count
        sold = sold + count
        UnmarkForSale(itemId, count)
      end
    end
    if progressed and merchantOpen then
      C_Timer.After(SELL_INTERVAL, Step)
    else
      merchantSelling = false
      if sold > 0 then
        print(("|cff33ff99[RosterbookSnipe]|r sold %d sniped item(s) to the vendor for %s"):format(sold, FormatMoney(earned)))
      end
    end
  end
  Step()
end

-- ---------------------------------------------------------------------------
-- Buying — every Blizzard purchase call fires from a real OnClick, before any
-- bookkeeping of our own, and only one purchase is in flight at a time. A
-- row that hasn't been live-searched yet (a scan result, or a market-data
-- item still waiting its turn in the queue) just gets searched on the first
-- click instead of buying — the live count has to exist before anything can
-- be purchased against it.
-- ---------------------------------------------------------------------------

local active -- itemId of the one candidate currently mid-purchase, or nil
local pendingItemPurchase -- { itemId, auctionID, quantity, price, value } for an item-lot buy awaiting confirmation
local moneyBeforePurchase -- GetMoney() right before the purchase call that's in flight, or nil

-- Running session total — the reference sniping add-on (Profiteer) keeps
-- exactly this and shows it live; ours tallies the same way, into the Snipe
-- tab's own status line (see sessionText in CreateTab/Refresh below).
local sessionBought, sessionSpent, sessionProfit = 0, 0, 0

local function RecordPurchase(spent, profit)
  sessionBought = sessionBought + 1
  sessionSpent = sessionSpent + spent
  sessionProfit = sessionProfit + profit
  Refresh()
end

-- How long to wait for a commodity quote/purchase reply before giving up on
-- it and re-checking the item instead. COMMODITY_PRICE_UPDATED,
-- COMMODITY_PRICE_UNAVAILABLE and COMMODITY_PURCHASE_SUCCEEDED/FAILED all
-- share the same silent-drop risk as the search events Research() already
-- has a timeout for (see top-of-file comment) — without one here, a single
-- dropped reply left "quoting"/"purchasing" stuck forever: active never
-- clears, so every further click (including "Buy top deal") on *any* item
-- became a no-op.
local PURCHASE_TIMEOUT = 5

-- cancelQuote: only true for the "quoting" stage, where nothing has been
-- committed yet so CancelCommoditiesPurchase is the right cleanup. By the
-- "purchasing" stage ConfirmCommoditiesPurchase has already been sent —
-- cancelling there would be meaningless (and the purchase may in fact have
-- gone through with only the confirming event dropped) — so that stage just
-- re-checks and moves on, same as the item-lot buy's own fallback timer.
local function WatchCommodityStage(itemId, state, cancelQuote)
  C_Timer.After(PURCHASE_TIMEOUT, function()
    local c = candidates[itemId]
    if c and c.state == state and active == itemId then
      if cancelQuote then C_AuctionHouse.CancelCommoditiesPurchase() end
      active = nil
      Research(itemId)
      Refresh()
    end
  end)
end

local function Buy_OnClick(itemId)
  local c = candidates[itemId]
  if not c or active then return end
  if c.state == "idle" or c.state == "empty" then
    Research(itemId)
    Refresh()
    return
  end
  if c.state ~= "ready" then return end
  if c.kind == "commodity" then
    C_AuctionHouse.StartCommoditiesPurchase(c.itemId, c.units)
    active = itemId
    c.state = "quoting"
    WatchCommodityStage(itemId, "quoting", true)
  elseif c.kind == "item" and c.lots[1] then
    local lot = c.lots[1]
    moneyBeforePurchase = GetMoney() -- PLAYER_MONEY below uses this to confirm the buy without waiting on AH events
    C_AuctionHouse.PlaceBid(lot.auctionID, lot.price) -- the buyout price buys it outright
    active = itemId
    c.state = "purchasing"
    pendingItemPurchase = { itemId = itemId, auctionID = lot.auctionID, quantity = lot.quantity,
      price = lot.price, value = c.value }
    C_Timer.After(2, function()
      if c.state == "purchasing" and active == itemId then
        active = nil
        Research(itemId) -- reveals whether the lot is gone (bought) or still there (failed)
      end
    end)
  end
  Refresh()
end

local function Confirm_OnClick(itemId)
  local c = candidates[itemId]
  if not c or active ~= itemId or c.state ~= "confirm" then return end
  moneyBeforePurchase = GetMoney() -- PLAYER_MONEY below uses this to confirm the buy without waiting on AH events
  C_AuctionHouse.ConfirmCommoditiesPurchase(c.itemId, c.units)
  c.state = "purchasing"
  WatchCommodityStage(itemId, "purchasing", false)
  Refresh()
end

-- Shared by every row's own button and the "Buy top deal" button: one click
-- either checks (a fresh/empty item), buys (a ready one) or confirms (a
-- commodity quote) — whichever applies to that item right now.
local function ClickCandidate(itemId)
  local c = candidates[itemId]
  if not c then return end
  if c.state == "confirm" then
    Confirm_OnClick(itemId)
  else
    Buy_OnClick(itemId)
  end
end

-- Minimum profit (AH price vs. vendor sell, in copper) a row must clear to
-- be shown or bought via "Buy top deal" — "Any amount" (0) shows everything,
-- same as before this filter existed. Persisted across sessions.
-- Sentinel well below any real copper amount, so "Any profit" shows
-- everything, even a loss — a plain number, so it's safe to write out to
-- SavedVariables (unlike -math.huge, which doesn't round-trip through WoW's
-- variable serializer).
local NO_MIN_PROFIT = -2000000000
local PROFIT_PRESETS = {
  { label = "Any", copper = NO_MIN_PROFIT },
  { label = "10c", copper = 10 },
  { label = "25c", copper = 25 },
  { label = "50c", copper = 50 },
  { label = "75c", copper = 75 },
  { label = "1s", copper = 100 },
  { label = "10s", copper = 1000 },
  { label = "25s", copper = 2500 },
}
local minProfitCopper = RosterbookSnipeDB.minProfitFilter or NO_MIN_PROFIT
local minProfitEditBox -- set by CreateTab

local function SetMinProfitFilter(copper)
  minProfitCopper = copper
  RosterbookSnipeDB.minProfitFilter = copper
  if minProfitEditBox then
    minProfitEditBox:SetText(copper == NO_MIN_PROFIT and "" or tostring(copper))
  end
  Refresh()
end

local function Profit(c)
  return c.value - c.summaryPrice
end

local function PassesFilter(c)
  return Profit(c) >= minProfitCopper
end

-- The first candidate, in rank order, that isn't known to have nothing left
-- to buy and clears the profit filter.
local function TopCandidate()
  for _, itemId in ipairs(order) do
    local c = candidates[itemId]
    if c and c.state ~= "empty" and PassesFilter(c) then
      return itemId
    end
  end
end

-- "Buy top deal" acts on this, not a fresh TopCandidate() every time: while
-- a scan is still running, every new page re-sorts `order` by profit (see
-- ResortCapAndRefresh), so the single highest-ranked item can keep changing
-- every second or two. Recomputing the top candidate on every click and
-- every Refresh() meant the item being checked kept getting swapped out
-- from under the check/buy flow before it ever finished — exactly the
-- reference sniping add-on's own reason for keeping a sticky `target`
-- instead of its sort order's current #1 (see its Buy.lua Next()/NextAt()).
-- Only advances once the locked item itself is actually done (bought out,
-- empty, or filtered out) — a re-sort that merely moves it down the list
-- doesn't knock it loose.
local topTarget
local function CurrentTopTarget()
  local c = topTarget and candidates[topTarget]
  if not (c and c.state ~= "empty" and PassesFilter(c)) then
    topTarget = TopCandidate()
  end
  return topTarget
end

-- ---------------------------------------------------------------------------
-- Full auction house scan — a summary (browse) scan of everything on sale.
-- Items resolve and appear INCREMENTALLY as pages and vendor-price loads
-- come back, rather than waiting for the entire (possibly tens-of-thousands
-- of items) scan to finish first — most common items already have a cached
-- vendor price, so those show up within the first page or two. No per-item
-- search here (that would mean thousands of SendSearchQuery calls); the
-- browse summary's cheapest price and total quantity are enough to find and
-- rank deals. The live per-item search above still runs once, right before
-- a purchase.
-- ---------------------------------------------------------------------------

local SCAN_IDLE = "idle"
scanState = SCAN_IDLE
local browseItems   -- itemId -> { price, onSale }
local pendingLoad    -- itemId -> true, vendor price not loaded yet
local loadTickerRunning = false
local scanButton, scanStatusText -- set by CreateTab
local topDealButton, topDealStatus -- set by CreateTab
local SCAN_CAP = 300 -- most it'll display, to keep the row pool and sort cost bounded
local LOAD_RETRY_INTERVAL = 2

-- The server never says up front how many items a browse scan will return,
-- so the percentage shown while scanning is an estimate — how many distinct
-- items the last scan this session actually found, refined every time one
-- finishes. Decent from the second scan on; a plain guess for the first.
local lastScanEstimate = 15000

local function UpdateScanButton()
  if not scanButton then return end
  scanButton:SetText(scanState == SCAN_RUNNING and "Stop" or "Scan")
end

local function SetScanStatus(text)
  if scanStatusText then scanStatusText:SetText(text) end
end

-- Merges one browse result into `browseItems`, returning its item ID (or nil
-- if it's not something this can ever price — a battle pet, or a 0/invalid
-- price or quantity).
local function BrowseAddResult(result)
  local key = result.itemKey
  local itemId = key and key.itemID
  if not itemId or (key.battlePetSpeciesID or 0) ~= 0 or not result.minPrice or result.minPrice <= 0
    or (result.totalQuantity or 0) <= 0 then
    return nil
  end
  local item = browseItems[itemId]
  if not item then
    browseItems[itemId] = { price = result.minPrice, onSale = result.totalQuantity }
  else
    item.onSale = item.onSale + result.totalQuantity
    if result.minPrice < item.price then
      item.price = result.minPrice
    end
  end
  return itemId
end

-- Every item the scan priced (not just the ones under MARGIN) — the player
-- asked to see every item's AH price, vendor price and profit, not a
-- pre-filtered subset. MARGIN still gates what's actually safe to buy live
-- (see ReadCommodity/ReadItemLots) since a browse summary's price can be a
-- little stale by the time of a real purchase.
local function UpsertCandidate(itemId, sellPrice)
  local item = browseItems[itemId]
  if not item then return end
  local c = candidates[itemId]
  if not c then
    local name, _, quality, _, _, _, _, _, _, icon = GetItemInfoCompat(itemId)
    c = NewCandidate(itemId, name, icon, quality, sellPrice)
    candidates[itemId] = c
    order[#order + 1] = itemId
  else
    c.value = sellPrice
  end
  c.summaryPrice = item.price
  c.onSale = item.onSale
end

local function ResortCapAndRefresh()
  table.sort(order, function(a, b)
    local ca, cb = candidates[a], candidates[b]
    return (ca.value - ca.summaryPrice) > (cb.value - cb.summaryPrice)
  end)
  for i = #order, SCAN_CAP + 1, -1 do
    candidates[order[i]] = nil
    order[i] = nil
  end
  Refresh()
end

-- Resolves whichever of `itemIds` already have a cached vendor price right
-- now (most common items do); anything else goes on the background loader.
local function ResolveSome(itemIds)
  local any = false
  for _, itemId in ipairs(itemIds) do
    if not candidates[itemId] then
      local sellPrice = GetSellPrice(itemId)
      if sellPrice and sellPrice > 0 then
        UpsertCandidate(itemId, sellPrice)
        any = true
      else
        pendingLoad[itemId] = true
        RequestLoadItemData(itemId)
      end
    end
  end
  return any
end

-- Keeps retrying whatever's left in `pendingLoad` every couple of seconds,
-- for as long as a scan is running or anything's still outstanding — runs
-- independently of the browse paging below it, so vendor-price loading
-- overlaps with (rather than waits on) the rest of the scan.
local function PumpPendingLoads()
  loadTickerRunning = false
  local any = false
  for itemId in pairs(pendingLoad) do
    local sellPrice = GetSellPrice(itemId)
    if sellPrice and sellPrice > 0 then
      pendingLoad[itemId] = nil
      UpsertCandidate(itemId, sellPrice)
      any = true
    else
      RequestLoadItemData(itemId)
    end
  end
  if any then ResortCapAndRefresh() end
  if scanState == SCAN_RUNNING or next(pendingLoad) ~= nil then
    loadTickerRunning = true
    C_Timer.After(LOAD_RETRY_INTERVAL, PumpPendingLoads)
  end
end

local function EnsurePendingTicker()
  if not loadTickerRunning then
    loadTickerRunning = true
    C_Timer.After(LOAD_RETRY_INTERVAL, PumpPendingLoads)
  end
end

local function RequestMoreThrottled()
  if not C_AuctionHouse.IsThrottledMessageSystemReady() then
    C_Timer.After(0.25, RequestMoreThrottled)
    return
  end
  if scanState == SCAN_RUNNING then
    C_AuctionHouse.RequestMoreBrowseResults()
  end
end

-- Watches for a page simply never arriving (the request itself got dropped,
-- not reported by any event) and asks again — otherwise a scan can silently
-- stop making progress and look stuck forever, which is the single biggest
-- thing that made a scan feel slow before this.
local NUDGE_AFTER, STALL_TIMEOUT = 4, 30
local lastPageAt, lastNudgeAt, scanId = 0, 0, 0
local StopScan -- forward-declared; defined below, called from the watchdog

local function ScanWatchdog(id)
  if id ~= scanId or scanState ~= SCAN_RUNNING then return end
  local idle = GetTime() - lastPageAt
  if idle >= STALL_TIMEOUT then
    StopScan("nothing from the server for 30s")
    return
  end
  if idle >= NUDGE_AFTER and GetTime() - lastNudgeAt >= NUDGE_AFTER then
    lastNudgeAt = GetTime()
    RequestMoreThrottled()
  end
  C_Timer.After(1, function() ScanWatchdog(id) end)
end

local function HandleBrowsePage(newItemIds)
  lastPageAt = GetTime()
  if ResolveSome(newItemIds) then
    ResortCapAndRefresh()
  end
  if next(pendingLoad) ~= nil then
    EnsurePendingTicker()
  end
  local onSale = 0
  for _ in pairs(browseItems) do onSale = onSale + 1 end
  if C_AuctionHouse.HasFullBrowseResults() then
    scanState = SCAN_IDLE
    lastScanEstimate = math.max(onSale, 1)
    UpdateScanButton()
    SetScanStatus(("scan done: %d distinct items on sale (showing top %d by profit)"):format(onSale, #order))
  else
    -- Capped at 99% while running: the estimate can undershoot the real
    -- total, and only an actual HasFullBrowseResults() means "done".
    local pct = math.min(99, math.floor(100 * onSale / lastScanEstimate))
    SetScanStatus(("scanning the auction house... %d%% (%d items found so far)"):format(pct, onSale))
    RequestMoreThrottled()
  end
end

local function StartScan()
  if scanState ~= SCAN_IDLE then return end
  if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
  browseItems, pendingLoad = {}, {}
  wipe(candidates)
  wipe(order)
  scanState = SCAN_RUNNING
  scanId = scanId + 1
  lastPageAt, lastNudgeAt = GetTime(), 0
  UpdateScanButton()
  SetScanStatus("scanning the auction house... 0%")
  C_AuctionHouse.SendBrowseQuery({ searchString = "", sorts = {}, filters = {}, itemClassFilters = {} })
  C_Timer.After(1, function() ScanWatchdog(scanId) end)
end

-- Stops paging for more results but keeps whatever's already been found and
-- resolved — the same partial-results-stay behavior the reference sniping
-- add-on uses, since there's nothing wrong with the rows already shown.
StopScan = function(reason)
  if scanState ~= SCAN_RUNNING then return end
  scanState = SCAN_IDLE
  UpdateScanButton()
  local onSale = 0
  for _ in pairs(browseItems or {}) do onSale = onSale + 1 end
  SetScanStatus(("scan stopped%s: %d distinct items found (showing top %d by profit)"):format(
    reason and (" (" .. reason .. ")") or "", onSale, #order))
end

local function ScanButton_OnClick()
  if scanState == SCAN_RUNNING then
    StopScan()
  else
    StartScan()
  end
end

-- ---------------------------------------------------------------------------
-- UI: a row pool inside a scroll frame, LibAHTab-hosted in the real Auction House.
-- ---------------------------------------------------------------------------

-- Fixed right-edge columns (Item name/status fills the rest on the left) —
-- anchored from the row's own right edge, not from sibling widgets, so a
-- long/short value in one column never shifts the others out of alignment.
local ROW_HEIGHT = 28
local BUTTON_W = 100
local COL_W = 86
local BUTTON_X = -4
local PROFIT_X = BUTTON_X - BUTTON_W - 10
local VENDOR_X = PROFIT_X - COL_W - 14
local COST_X = VENDOR_X - COL_W - 14
local NAME_RIGHT = COST_X - COL_W - 10

local rows = {}
local scrollChild

local function CreateRow(parent, index)
  local row = CreateFrame("Frame", nil, parent)
  row:SetSize(1, ROW_HEIGHT)
  row:SetPoint("TOPLEFT", 0, -(index - 1) * ROW_HEIGHT)
  row:SetPoint("TOPRIGHT", 0, -(index - 1) * ROW_HEIGHT)

  row.icon = row:CreateTexture(nil, "ARTWORK")
  row.icon:SetSize(ROW_HEIGHT - 4, ROW_HEIGHT - 4)
  row.icon:SetPoint("LEFT", 2, 0)

  row.name = row:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  row.name:SetPoint("LEFT", row.icon, "RIGHT", 6, 0)
  row.name:SetPoint("RIGHT", row, "RIGHT", NAME_RIGHT, 0)
  row.name:SetJustifyH("LEFT")

  row.cost = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  row.cost:SetPoint("RIGHT", row, "RIGHT", COST_X, 0)
  row.cost:SetWidth(COL_W)
  row.cost:SetJustifyH("RIGHT")

  row.vendor = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  row.vendor:SetPoint("RIGHT", row, "RIGHT", VENDOR_X, 0)
  row.vendor:SetWidth(COL_W)
  row.vendor:SetJustifyH("RIGHT")

  row.profit = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  row.profit:SetPoint("RIGHT", row, "RIGHT", PROFIT_X, 0)
  row.profit:SetWidth(COL_W)
  row.profit:SetJustifyH("RIGHT")

  row.button = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
  row.button:SetSize(BUTTON_W, 22)
  row.button:SetPoint("RIGHT", row, "RIGHT", BUTTON_X, 0)
  row.button:SetScript("OnClick", function() ClickCandidate(row.itemId) end)

  return row
end

local STATE_LABELS = {
  searching = "checking...",
  quoting = "getting a price...",
  purchasing = "buying...",
}

local function UpdateRow(row, c)
  row.itemId = c.itemId
  row.name:SetText(c.name or ("Item #" .. c.itemId))
  if c.icon then row.icon:SetTexture(c.icon) end

  row.cost:SetText(FormatMoney(c.summaryPrice))
  row.vendor:SetText(FormatMoney(c.value))
  local profit = c.value - (c.summaryPrice or 0)
  row.profit:SetText(FormatMoney(profit))
  row.profit:SetTextColor(profit > 0 and 0.4 or 1, profit > 0 and 1 or 0.3, profit > 0 and 0.4 or 0.3)

  if c.state == "empty" then
    row.name:SetText((c.name or ("Item #" .. c.itemId)) .. GREY .. " — nothing under margin right now|r")
  elseif c.state == "ready" then
    local extra = c.kind == "commodity" and ("%d @ %s"):format(c.units, FormatMoney(c.unitPrice))
      or ("%d listing(s) @ %s"):format(c.units, FormatMoney(c.unitPrice))
    row.name:SetText((c.name or ("Item #" .. c.itemId)) .. GREY .. " — " .. extra .. "|r")
  elseif c.state == "confirm" then
    row.name:SetText((c.name or ("Item #" .. c.itemId)) .. GREY .. (" — confirm %s for %d|r"):format(FormatMoney(c.unitPrice), c.units))
  elseif STATE_LABELS[c.state] then
    row.name:SetText((c.name or ("Item #" .. c.itemId)) .. GREY .. " — " .. STATE_LABELS[c.state] .. "|r")
  end

  local clickable = (active == nil and (c.state == "idle" or c.state == "empty" or c.state == "ready"))
    or (active == c.itemId and c.state == "confirm")
  row.button:SetEnabled(clickable)
  local label = "Buy"
  if c.state == "confirm" then label = "Confirm"
  elseif c.state == "idle" or c.state == "empty" then label = "Check" end
  row.button:SetText(label)
end

-- Appended to the top-deal status line so the running session total is
-- always visible without its own row (see RecordPurchase above).
local function SessionSummary()
  if sessionBought == 0 then return "" end
  return ("  |  this session: %d bought, %s spent, %s profit"):format(
    sessionBought, FormatMoney(sessionSpent), FormatMoney(sessionProfit))
end

Refresh = function()
  if not scrollChild then return end
  local shown = 0
  for _, itemId in ipairs(order) do
    local c = candidates[itemId]
    if PassesFilter(c) then
      shown = shown + 1
      local row = rows[shown]
      if not row then
        row = CreateRow(scrollChild, shown)
        rows[shown] = row
      else
        row:SetPoint("TOPLEFT", 0, -(shown - 1) * ROW_HEIGHT)
        row:SetPoint("TOPRIGHT", 0, -(shown - 1) * ROW_HEIGHT)
      end
      row:Show()
      UpdateRow(row, c)
    end
  end
  for i = shown + 1, #rows do
    rows[i]:Hide()
  end
  scrollChild:SetHeight(math.max(1, shown * ROW_HEIGHT))

  if topDealButton then
    local itemId = CurrentTopTarget()
    local c = itemId and candidates[itemId]
    topDealButton:SetEnabled(c ~= nil and (active == nil or active == itemId))
    local summary = SessionSummary()
    if not c then
      topDealStatus:SetText("no deals found" .. summary)
    elseif c.state == "ready" then
      topDealStatus:SetText(("next: %s — %s%s"):format(c.name or ("Item #" .. c.itemId), FormatMoney(c.value), summary))
    elseif c.state == "confirm" then
      topDealStatus:SetText(("confirm buying %s%s"):format(c.name or ("Item #" .. c.itemId), summary))
    else
      topDealStatus:SetText(("next: %s — click to check it first%s"):format(c.name or ("Item #" .. c.itemId), summary))
    end
    -- Pre-warms the top of the list in the background (a live search isn't
    -- purchase-protected, only the buy call itself is) so "Buy top deal" is
    -- usually already "ready" the first time it's pressed, instead of every
    -- fresh item needing its own separate check-then-buy pair of clicks.
    if c and c.state == "idle" and active == nil then
      Research(itemId)
    end
  end
end

local function CreateTab(parent)
  local panel = CreateFrame("Frame", "RosterbookSnipeTab", parent)
  panel:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, -28)
  panel:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", -8, 28)

  local header = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
  header:SetPoint("TOPLEFT", 8, -8)
  header:SetText("RosterBook Snipe")

  scanButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
  scanButton:SetSize(90, 22)
  scanButton:SetText("Scan")
  scanButton:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -6)
  scanButton:SetScript("OnClick", ScanButton_OnClick)

  scanStatusText = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  scanStatusText:SetPoint("LEFT", scanButton, "RIGHT", 10, 0)
  scanStatusText:SetPoint("RIGHT", panel, "RIGHT", -8, 0)
  scanStatusText:SetJustifyH("LEFT")
  scanStatusText:SetText("Click Scan to check the whole auction house for underpriced items.")

  topDealButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
  topDealButton:SetSize(140, 22)
  topDealButton:SetText("Buy top deal")
  topDealButton:SetPoint("TOPLEFT", scanButton, "BOTTOMLEFT", 0, -6)
  topDealButton:SetScript("OnClick", function()
    local itemId = CurrentTopTarget()
    if itemId then ClickCandidate(itemId) end
  end)

  topDealStatus = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  topDealStatus:SetPoint("LEFT", topDealButton, "RIGHT", 10, 0)
  topDealStatus:SetPoint("RIGHT", panel, "RIGHT", -8, 0)
  topDealStatus:SetJustifyH("LEFT")

  -- Minimum profit filter — a free-form copper amount, or a quick pick from
  -- the Presets menu. Either way it drives SetMinProfitFilter, which filters
  -- both the list and what "Buy top deal" acts on.
  local filterLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  filterLabel:SetPoint("TOPLEFT", topDealButton, "BOTTOMLEFT", 0, -10)
  filterLabel:SetText("Min profit (copper):")

  minProfitEditBox = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
  minProfitEditBox:SetSize(60, 20)
  minProfitEditBox:SetPoint("LEFT", filterLabel, "RIGHT", 6, 0)
  minProfitEditBox:SetAutoFocus(false)
  minProfitEditBox:SetNumeric(true)
  minProfitEditBox:SetText(minProfitCopper == NO_MIN_PROFIT and "" or tostring(minProfitCopper))
  minProfitEditBox:SetScript("OnEnterPressed", function(self)
    local n = tonumber(self:GetText())
    SetMinProfitFilter(n and math.max(0, math.floor(n)) or NO_MIN_PROFIT)
    self:ClearFocus()
  end)

  local presetButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
  presetButton:SetSize(90, 20)
  presetButton:SetText("Presets")
  presetButton:SetPoint("LEFT", minProfitEditBox, "RIGHT", 6, 0)

  local presetMenu = CreateFrame("Frame", nil, panel)
  presetMenu:SetSize(90, #PROFIT_PRESETS * 20)
  presetMenu:SetPoint("TOPLEFT", presetButton, "BOTTOMLEFT", 0, -2)
  presetMenu:Hide()
  for i, preset in ipairs(PROFIT_PRESETS) do
    local optionButton = CreateFrame("Button", nil, presetMenu, "UIPanelButtonTemplate")
    optionButton:SetSize(90, 20)
    optionButton:SetText(preset.label)
    optionButton:SetPoint("TOPLEFT", 0, -(i - 1) * 20)
    optionButton:SetScript("OnClick", function()
      SetMinProfitFilter(preset.copper)
      presetMenu:Hide()
    end)
  end
  presetButton:SetScript("OnClick", function()
    presetMenu:SetShown(not presetMenu:IsShown())
  end)

  -- Column headers, aligned to the same fixed offsets `CreateRow` anchors its
  -- columns to (minus the scrollbar's 26px, which the rows below also lose).
  local function ColumnHeader(text, x)
    local fs = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    fs:SetPoint("TOPRIGHT", panel, "TOPRIGHT", x - 26, -112)
    fs:SetWidth(COL_W)
    fs:SetJustifyH("RIGHT")
    fs:SetText(text)
    return fs
  end
  local itemHeader = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  itemHeader:SetPoint("TOPLEFT", 8, -112)
  itemHeader:SetText("Item")

  ColumnHeader("Cost", COST_X)
  ColumnHeader("Vendor", VENDOR_X)
  ColumnHeader("Profit", PROFIT_X)

  local scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 4, -118)
  scroll:SetPoint("BOTTOMRIGHT", -26, 4)

  scrollChild = CreateFrame("Frame", nil, scroll)
  scrollChild:SetSize(1, 1)
  scroll:SetScrollChild(scrollChild)
  -- A ScrollFrame doesn't stretch its child's width on its own (only height
  -- tracks content) — without this, scrollChild stays 1px wide forever, and
  -- every column anchored from a row's RIGHT edge (everything but the icon)
  -- ends up off in negative-width space and never renders.
  scroll:SetScript("OnSizeChanged", function(self, width) scrollChild:SetWidth(width) end)
  scrollChild:SetWidth(math.max(1, scroll:GetWidth()))

  return panel
end

local tabCreated = false
local function EnsureTab()
  if tabCreated or not AuctionHouseFrame then return end
  tabCreated = true
  local panel = CreateTab(AuctionHouseFrame)
  local LibAHTab = LibStub and LibStub("LibAHTab-1-0", true)
  if LibAHTab then
    LibAHTab:CreateTab("RosterbookSnipe", panel, "Snipe", "RosterBook: underpriced listings worth buying")
  else
    -- LibAHTab ships with Auctionator; without it, fall back to a corner toggle.
    local toggle = CreateFrame("Button", nil, AuctionHouseFrame, "UIPanelButtonTemplate")
    toggle:SetSize(90, 22)
    toggle:SetText("Snipe")
    toggle:SetPoint("TOPRIGHT", AuctionHouseFrame, "TOPRIGHT", -30, -2)
    toggle:SetScript("OnClick", function() panel:SetShown(not panel:IsShown()) end)
    panel:Hide()
  end
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------

local events = CreateFrame("Frame")
for _, e in ipairs({
  "AUCTION_HOUSE_SHOW",
  "AUCTION_HOUSE_CLOSED",
  "ITEM_SEARCH_RESULTS_UPDATED",
  "COMMODITY_SEARCH_RESULTS_UPDATED",
  "COMMODITY_PRICE_UPDATED",
  "COMMODITY_PRICE_UNAVAILABLE",
  "COMMODITY_PURCHASE_SUCCEEDED",
  "COMMODITY_PURCHASE_FAILED",
  "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED",
  "AUCTION_HOUSE_BROWSE_RESULTS_ADDED",
  "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED",
  "PLAYER_MONEY",
  "MERCHANT_SHOW",
  "MERCHANT_CLOSED",
}) do
  events:RegisterEvent(e)
end

local function OnEvent(_, event, ...)
  if event == "AUCTION_HOUSE_SHOW" then
    EnsureTab()
    -- Nothing is shown until a scan runs — this tab is about what's on the
    -- auction house, not what's already in your bags/bank.
    Refresh()

  elseif event == "AUCTION_HOUSE_CLOSED" then
    active = nil
    scanState = SCAN_IDLE
    UpdateScanButton()

  elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
    local itemKey = ...
    local c = itemKey and candidates[itemKey.itemID]
    if c and c.state == "searching" then
      -- This event can fire once with nothing in it yet, before the real
      -- page of results arrives — confirmed against the reference sniping
      -- add-on's own Buy flow, which guards against exactly this. Without
      -- the guard, that empty firing got read as "nothing for sale" and
      -- flipped the row to "empty" immediately; the real results that
      -- followed were then ignored outright, since by then c.state was no
      -- longer "searching" — Check looked like it never found anything.
      if C_AuctionHouse.GetNumItemSearchResults(itemKey) == 0
        and not (C_AuctionHouse.HasFullItemSearchResults and C_AuctionHouse.HasFullItemSearchResults(itemKey)) then
        return
      end
      ReadItemLots(c)
      -- A pending item-lot buy resolves here, not at the purchase call
      -- itself: if the lot we bid on is simply gone, the bid went through.
      local pending = pendingItemPurchase
      if pending and pending.itemId == itemKey.itemID then
        local stillThere = false
        for _, lot in ipairs(c.lots) do
          if lot.auctionID == pending.auctionID then stillThere = true end
        end
        if not stillThere then
          MarkForSale(pending.itemId, pending.quantity)
          RecordPurchase(pending.price, pending.value * pending.quantity - pending.price)
        end
        pendingItemPurchase = nil
      end
      Refresh()
    end

  elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
    local itemId = ...
    local c = itemId and candidates[itemId]
    if c and c.state == "searching" then
      -- Same interim-empty-firing guard as ITEM_SEARCH_RESULTS_UPDATED above.
      if C_AuctionHouse.GetNumCommoditySearchResults(itemId) == 0
        and not (C_AuctionHouse.HasFullCommoditySearchResults and C_AuctionHouse.HasFullCommoditySearchResults(itemId)) then
        return
      end
      ReadCommodity(c)
      Refresh()
    end

  elseif event == "COMMODITY_PRICE_UPDATED" then
    local c = active and candidates[active]
    if c and c.state == "quoting" then
      local _, totalPrice = ...
      if totalPrice and totalPrice <= c.value * MARGIN * c.units and totalPrice <= GetMoney() then
        c.unitPrice = math.floor(totalPrice / c.units)
        c.quotedTotal = totalPrice -- exact spend, for the running session total below
        c.state = "confirm"
      else
        -- Printed rather than left silent: a cancelled quote used to look
        -- exactly like "Buy top deal did nothing", with no way to tell a
        -- real failure from the player just not having clicked hard enough.
        print(("|cffff9900[RosterbookSnipe]|r %s: quote of %s for %d wasn't cheap enough or cost more than you have - rechecking."):format(
          c.name or ("Item #" .. c.itemId), FormatMoney(totalPrice or 0), c.units))
        C_AuctionHouse.CancelCommoditiesPurchase()
        active = nil
        Research(c.itemId)
      end
      Refresh()
    end

  elseif event == "COMMODITY_PRICE_UNAVAILABLE" then
    local c = active and candidates[active]
    if c and c.state == "quoting" then
      active = nil
      Research(c.itemId)
      Refresh()
    end

  elseif event == "COMMODITY_PURCHASE_SUCCEEDED" or event == "COMMODITY_PURCHASE_FAILED" then
    local c = active and candidates[active]
    if c and c.state == "purchasing" then
      if event == "COMMODITY_PURCHASE_SUCCEEDED" then
        MarkForSale(c.itemId, c.units)
        local spent = c.quotedTotal or (c.unitPrice * c.units)
        RecordPurchase(spent, c.value * c.units - spent)
      end
      active = nil
      Research(c.itemId)
      Refresh()
    end

  elseif event == "PLAYER_MONEY" then
    -- The surest, fastest sign a purchase actually went through — gold
    -- leaving the bags happens the instant the server accepts the purchase,
    -- same insight the reference sniping add-on's own Buy flow uses, rather
    -- than waiting on COMMODITY_PURCHASE_SUCCEEDED or the lot-gone recheck,
    -- either of which can lag behind (or, per the top-of-file timeout
    -- comments, simply get dropped) during heavy scan traffic.
    local c = active and candidates[active]
    if c and c.state == "purchasing" and moneyBeforePurchase then
      local spentSoFar = moneyBeforePurchase - GetMoney()
      if c.kind == "commodity" then
        local expected = c.quotedTotal or (c.unitPrice * c.units)
        if spentSoFar >= expected * 0.5 then
          moneyBeforePurchase = nil
          MarkForSale(c.itemId, c.units)
          RecordPurchase(expected, c.value * c.units - expected)
          active = nil
          Research(c.itemId)
          Refresh()
        end
      elseif pendingItemPurchase and pendingItemPurchase.itemId == active
        and spentSoFar >= pendingItemPurchase.price * 0.5 then
        local pending = pendingItemPurchase
        moneyBeforePurchase, pendingItemPurchase = nil, nil
        MarkForSale(pending.itemId, pending.quantity)
        RecordPurchase(pending.price, pending.value * pending.quantity - pending.price)
        active = nil
        Research(pending.itemId)
        Refresh()
      end
    end

  elseif event == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" then
    if scanState == SCAN_RUNNING then RequestMoreThrottled() end
    -- Any live search queued during heavy scan traffic can be the one that
    -- gets dropped (not just the scan's own page request) — resend it right
    -- away instead of leaving it to time out after SEARCH_TIMEOUT seconds,
    -- same as the reference sniping add-on's own Buy flow does.
    for _, c in pairs(candidates) do
      if c.state == "searching" and c.resend then c.resend() end
    end

  elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
    if scanState ~= SCAN_RUNNING then return end
    local added = ...
    local newIds = {}
    if type(added) == "table" then
      for _, r in ipairs(added) do
        local id = BrowseAddResult(r)
        if id then newIds[#newIds + 1] = id end
      end
    end
    HandleBrowsePage(newIds)

  elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
    if scanState ~= SCAN_RUNNING then return end
    wipe(browseItems)
    local newIds = {}
    for _, r in ipairs(C_AuctionHouse.GetBrowseResults()) do
      local id = BrowseAddResult(r)
      if id then newIds[#newIds + 1] = id end
    end
    HandleBrowsePage(newIds)

  elseif event == "MERCHANT_SHOW" then
    merchantOpen = true
    C_Timer.After(0.3, SellMarkedItems) -- give the merchant window a moment to finish opening

  elseif event == "MERCHANT_CLOSED" then
    merchantOpen = false
  end
end

events:SetScript("OnEvent", function(self, event, ...)
  local ok, err = pcall(OnEvent, self, event, ...)
  if not ok then print("|cffff0000[" .. ADDON .. " ERROR]|r", err) end
end)
