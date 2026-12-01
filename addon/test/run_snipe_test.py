"""
Smoke-tests RosterbookSnipe.lua's pure logic (the full-AH scan pipeline and
the buy flow's state machine) against a mocked WoW API, inside Lua 5.1 (the
version WoW uses). It can't exercise LibAHTab or the real Auction House
frame — those need a live client — but everything from SendBrowseQuery
through to a finished, profit-sorted candidate list, and from a Buy click
through to a completed commodity purchase, runs the same way here as in the
game.

  python3 addon/test/run_snipe_test.py
"""
import pathlib
import lupa.lua51 as lupa

ROOT = pathlib.Path(__file__).resolve().parents[1]

MOCK = r'''
local t = 1792593450
function time() return t end
function GetTime() return t end
function GetMoney() return 1000000 end
function wipe(t) for k in pairs(t) do t[k] = nil end return t end
function UnitName() return "Faashri" end
function GetRealmName() return "Area 52" end
NUM_BAG_SLOTS = 4

-- A tiny mutable bag: bags[bagId][slot] = { itemID, stackCount, isLocked, hasNoValue } or nil.
local bags = { [0] = {} }
function SetBagSlot(bag, slot, info) bags[bag] = bags[bag] or {}; bags[bag][slot] = info end
C_Container = {
  GetContainerNumSlots = function(bag) return bags[bag] and 5 or 0 end,
  GetContainerItemInfo = function(bag, slot) return bags[bag] and bags[bag][slot] end,
  UseContainerItem = function(bag, slot) if bags[bag] then bags[bag][slot] = nil end end,
}

local timers = {}
C_Timer = {
  After = function(_, fn) timers[#timers + 1] = fn end,
  NewTimer = function(_, fn) local h = { Cancel = function() end }; timers[#timers + 1] = fn; return h end,
}
function RunTimers()
  for _ = 1, 10 do -- a few rounds, since a timer can schedule another
    if #timers == 0 then return end
    local fns = timers
    timers = {}
    for _, fn in ipairs(fns) do fn() end
  end
end

local frames = {}
function CreateFrame(kind, name, parent, template)
  local f = { events = {}, kind = kind, shown = true }
  function f:RegisterEvent(e) self.events[e] = true end
  function f:UnregisterEvent(e) self.events[e] = nil end
  function f:IsEventRegistered(e) return self.events[e] end
  function f:SetScript(_, fn) self.onEvent = fn end
  function f:SetPoint() end
  function f:SetSize(w, h) self.width = w end
  function f:GetWidth() return self.width or 0 end
  function f:CreateTexture() return CreateFrame("Texture") end
  function f:CreateFontString() return CreateFrame("FontString") end
  function f:SetTexture() end
  function f:SetText(text) self.text = text end
  function f:GetText() return self.text end
  function f:SetJustifyH() end
  function f:SetWidth(w) self.width = w end
  function f:SetTextColor() end
  function f:SetScrollChild() end
  function f:SetHeight() end
  function f:Show() self.shown = true end
  function f:Hide() self.shown = false end
  function f:IsShown() return self.shown end
  function f:SetShown(v) self.shown = v end
  function f:SetEnabled(v) self.enabled = v end
  function f:IsObjectType() return false end
  function f:SetAutoFocus() end
  function f:SetNumeric() end
  function f:ClearFocus() end
  frames[#frames + 1] = f
  return f
end
function FireEvent(e, ...) for _, f in ipairs(frames) do if f.events[e] then f.onEvent(f, e, ...) end end end
function AllFrames() return frames end
function FindButton(text)
  for _, f in ipairs(frames) do
    if f.kind == "Button" and f.text == text then return f end
  end
end
function CountVisibleRows()
  local n = 0
  for _, f in ipairs(frames) do
    if f.kind == "Frame" and f.cost and f.shown then n = n + 1 end
  end
  return n
end

AuctionHouseFrame = CreateFrame("Frame")
LibStub = function() return nil end -- exercises the fallback-toggle path, since we have no real LibAHTab

-- A tiny three-item auction house: item 100 (a commodity, two postings,
-- vendors for 100c/unit) and item 200 (unique gear, one posting, vendors for
-- 5000c) are both priced well under vendor value; item 300 is priced ABOVE
-- its vendor value (a bad "deal") and must still show up in the list, not be
-- filtered out — the player wants to see every item's numbers, not just the
-- ones already worth buying.
local vendorPrice = { [100] = 100, [200] = 5000, [300] = 10 }
local browseResults = {
  { itemKey = { itemID = 100 }, minPrice = 40, totalQuantity = 12 },
  { itemKey = { itemID = 200 }, minPrice = 1000, totalQuantity = 1 },
  { itemKey = { itemID = 300 }, minPrice = 500, totalQuantity = 1 },
}
local fullResults = false
function FireBrowseAdded()
  fullResults = true -- a single page is "everything" for this test
  FireEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", browseResults)
end
-- A second, separate single-item page that does NOT complete the scan, for
-- testing Stop mid-scan.
function FireBrowsePartialPage()
  fullResults = false
  FireEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", { { itemKey = { itemID = 100 }, minPrice = 40, totalQuantity = 12 } })
end

local commodityPurchased, bidPlaced, commodityBought = false, false, false
C_AuctionHouse = {
  SendBrowseQuery = function() end,
  RequestMoreBrowseResults = function() end,
  HasFullBrowseResults = function() return fullResults end,
  GetBrowseResults = function() return browseResults end,
  IsThrottledMessageSystemReady = function() return true end,
  MakeItemKey = function(id) return { itemID = id } end,
  SendSearchQuery = function(key)
    -- Simulates the server's reply arriving (synchronously, for simplicity —
    -- the state machine doesn't care whether it's sync or async).
    if key.itemID == 100 or key.itemID == 300 then
      FireEvent("COMMODITY_SEARCH_RESULTS_UPDATED", key.itemID)
    elseif key.itemID == 200 then
      FireEvent("ITEM_SEARCH_RESULTS_UPDATED", key)
    end
  end,
  GetNumCommoditySearchResults = function(id)
    if id == 100 and not commodityBought then return 2 end
    if id == 300 then return 1 end
    return 0
  end,
  GetCommoditySearchResultInfo = function(id, i)
    if id == 100 and not commodityBought then
      if i == 1 then return { unitPrice = 40, quantity = 10, containsOwnerItem = false } end
      if i == 2 then return { unitPrice = 45, quantity = 2, containsOwnerItem = false } end
    elseif id == 300 and i == 1 then
      return { unitPrice = 500, quantity = 5, containsOwnerItem = false } -- priced above its own vendor value
    end
  end,
  GetNumItemSearchResults = function(key) return (key.itemID == 200 and not bidPlaced) and 1 or 0 end,
  GetItemSearchResultInfo = function(key, i)
    if key.itemID ~= 200 or bidPlaced or i ~= 1 then return nil end
    return { auctionID = 555, buyoutAmount = 1000, containsOwnerItem = false }
  end,
  StartCommoditiesPurchase = function(itemId, qty)
    commodityPurchased = true
    -- Deferred, like the real client: the quote event never arrives within
    -- the same call (this is an async server round trip), only afterward.
    C_Timer.After(0, function()
      FireEvent("COMMODITY_PRICE_UPDATED", qty, qty * 40) -- 40c/unit
    end)
  end,
  ConfirmCommoditiesPurchase = function() commodityBought = true end,
  CancelCommoditiesPurchase = function() end,
  PlaceBid = function() bidPlaced = true end, -- the lot is gone from here on (see GetItemSearchResultInfo above)
}
function WasCommodityPurchaseStarted() return commodityPurchased end
function WasBidPlaced() return bidPlaced end

C_Item = {
  GetItemInfo = function(id)
    -- name, link, quality, level, minLevel, type, subType, stackCount, equipLoc, texture, sellPrice
    return ("Item #%d"):format(id), nil, 1, 1, 1, "", "", 1, "", 100000 + id, vendorPrice[id]
  end,
  RequestLoadItemDataByID = function() end,
}

RosterbookMarketDataDB = nil -- no synced data: the scan is the only source in this test
'''


def main():
    lua = lupa.LuaRuntime(unpack_returned_tuples=True)
    lua.execute(MOCK)
    src = (ROOT / "RosterbookSnipe" / "RosterbookSnipe.lua").read_text()
    lua.globals()["__src"] = src
    fn = lua.eval("loadstring(__src)")
    assert fn, "syntax error loading RosterbookSnipe.lua"
    fn("RosterbookSnipe")

    g = lua.globals()

    def check(cond, msg):
        if not cond:
            raise SystemExit(f"FAIL: {msg}")

    def scan_status():
        for f in g.AllFrames().values():
            if f.kind == "FontString" and f.text and ("scan" in f.text.lower() or "click scan" in f.text.lower()):
                return f
        return None

    g.FireEvent("AUCTION_HOUSE_SHOW")
    g.RunTimers()

    scan_button = g.FindButton("Scan")
    check(scan_button is not None, "no Scan button was created")
    scan_button.onEvent()  # click Scan -> StartScan() -> SendBrowseQuery
    g.RunTimers()

    g.FireBrowseAdded()  # the one page of browse results arrives
    g.RunTimers()  # drives the vendor-price loading loop to completion

    rows = g.CountVisibleRows()
    check(rows == 3, f"expected 3 rows after the scan (including the unprofitable item), got {rows}")

    top_deal_button = g.FindButton("Buy top deal")
    check(top_deal_button is not None, "no 'Buy top deal' button was created")
    top_deal_status = None
    for f in g.AllFrames().values():
        if f.kind == "FontString" and f.text and f.text.startswith("next:"):
            top_deal_status = f
            break
    check(top_deal_status is not None, "expected a 'next: ...' status next to the Buy top deal button")
    check("Item #200" in top_deal_status.text, f"expected the highest-profit item (200) ranked first, status said: {top_deal_status.text}")

    # The top-ranked item (200) pre-warms itself in the background as soon as
    # the scan settles — "Buy top deal" should already be a real Buy, not a
    # Check, the first time it's pressed.
    check("Item #200 — " in top_deal_status.text and "click to check" not in top_deal_status.text,
          f"expected item 200 to already be live-checked (pre-warmed) by now, status said: {top_deal_status.text}")

    # Check the other two rows — including item 300, which is priced above
    # its own vendor value and must NOT turn into a buyable deal, just show
    # up with its real (negative) numbers.
    check_buttons = [f for f in g.AllFrames().values() if f.kind == "Button" and f.text == "Check"]
    check(len(check_buttons) == 2, f"expected 2 'Check' buttons (items 100 and 300; 200 is pre-warmed already), got {len(check_buttons)}")
    for btn in check_buttons:
        btn.onEvent()
        g.RunTimers()

    buy_buttons = [f for f in g.AllFrames().values() if f.kind == "Button" and f.text == "Buy" and f.enabled]
    check(len(buy_buttons) == 2, f"expected exactly the 2 profitable deals buyable after checking all 3 rows, got {len(buy_buttons)}")

    for btn in buy_buttons:
        btn.onEvent()  # the actual purchase
        g.RunTimers()  # lets the (deferred, like the real client) quote event arrive
        confirm_buttons = [f for f in g.AllFrames().values() if f.kind == "Button" and f.text == "Confirm" and f.enabled]
        if confirm_buttons:
            # a commodity purchase needs its own confirm step, then a result
            # event, before the "only one purchase in flight" lock releases.
            confirm_buttons[0].onEvent()
            g.FireEvent("COMMODITY_PURCHASE_SUCCEEDED")
        g.RunTimers()  # lets the item-lot path's own re-check timer run too

    check(g.WasCommodityPurchaseStarted(), "StartCommoditiesPurchase was never called for the commodity deal")
    check(g.WasBidPlaced(), "PlaceBid was never called for the item-lot deal")
    check(top_deal_status.text == "no deals found",
          f"expected 'Buy top deal' to report nothing left once every row is bought or unprofitable, got: {top_deal_status.text}")

    # Both purchases should now be marked to sell for this character.
    marks = g.RosterbookSnipeDB["toSell"]["Faashri-Area 52"]
    check(marks[100] == 12, f"expected 12 units of item 100 marked to sell (the commodity buy), got: {marks[100]}")
    check(marks[200] == 1, f"expected 1 unit of item 200 marked to sell (the item-lot buy), got: {marks[200]}")

    # Visiting a vendor with exactly those items in the bags should sell them
    # and clear the marks, without touching an unrelated item in another slot.
    g.SetBagSlot(0, 1, lua.table_from({"itemID": 100, "stackCount": 12, "isLocked": False, "hasNoValue": False}))
    g.SetBagSlot(0, 2, lua.table_from({"itemID": 200, "stackCount": 1, "isLocked": False, "hasNoValue": False}))
    g.SetBagSlot(0, 3, lua.table_from({"itemID": 999, "stackCount": 1, "isLocked": False, "hasNoValue": False})) # unrelated, not marked
    g.FireEvent("MERCHANT_SHOW")
    g.RunTimers()

    check(marks[100] is None, f"expected item 100's mark cleared after selling, got: {marks[100]}")
    check(marks[200] is None, f"expected item 200's mark cleared after selling, got: {marks[200]}")
    get_slot = g.C_Container["GetContainerItemInfo"]
    sold_100 = get_slot(0, 1)
    sold_200 = get_slot(0, 2)
    kept_999 = get_slot(0, 3)
    check(sold_100 is None, "expected item 100's stack to be sold (removed from its slot)")
    check(sold_200 is None, "expected item 200's stack to be sold (removed from its slot)")
    check(kept_999 is not None, "expected the unrelated, unmarked item to be left alone")

    # Stop-mid-scan: click Scan again (now idle), let one partial page arrive
    # (not the full result set), then click the same button again — it
    # should read "Stop" while running and go back to "Scan" once stopped,
    # keeping whatever was already found instead of clearing the list.
    scan_button.onEvent()
    g.RunTimers()
    check(scan_button.text == "Stop", f"expected the Scan button to read 'Stop' while a scan runs, got: {scan_button.text}")
    g.FireBrowsePartialPage()
    g.RunTimers()
    check("%" in scan_status().text, f"expected a percentage in the scan status while running, got: {scan_status().text}")
    scan_button.onEvent()  # Stop
    check(scan_button.text == "Scan", f"expected the Scan button to read 'Scan' again after stopping, got: {scan_button.text}")
    check("stopped" in scan_status().text, f"expected the status to say the scan was stopped, got: {scan_status().text}")
    check(g.CountVisibleRows() >= 1, "expected the rows found before Stop to stay on screen")

    print("ok: scan -> profit-ranked deals -> check -> buy flow ran without a Lua error, for both a commodity and an item-lot deal, and Scan/Stop toggling works")


if __name__ == "__main__":
    main()
