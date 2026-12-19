# Changelog

All notable changes to the RosterBook add-ons. Dates are release-tag dates; versions refer to `Rosterbook`/`Rosterbook_UI` unless noted.

## 0.6.3

**Added**
- List/compact view toggle for Gear, Bags and Bank — compact shows icon-only grids like the in-game bags, list keeps icon + name; the toggle sits above the tab row and applies everywhere
- Blizzard theme (Settings → Appearance): native dialog border, portrait and gold accent, to match the game's own UI instead of the flat default look
- Gear tab redesigned as a paperdoll: slots laid out in two labelled columns (Head–Wrist, Hands–Trinkets) with the weapon slots centred underneath, same arrangement as the character pane

## 0.6.2

**Fixed**
- Mail Runner now works standalone in-game: shows every bag item by default (BOE/Trade/Reagent checkboxes narrow it down instead of gating display entirely)
- Bank Alt button fills recipient/subject even when there's nothing to attach
- Mail Runner prefers its own live bag scan over a stale desktop-synced job
- Packaging fix: Mail, Mail Runner, Disenchant, Opportunities and Snipe are now actually included in the release (previously only Rosterbook/Rosterbook_UI shipped)

**Changed**
- Mail Runner's opacity/text-size now live-syncs from the main panel's own Settings instead of keeping a second copy

## 0.6.1

**Added**
- Bank-alt mail routing: `RosterbookMail` syncs the desktop app's routing plan (Trade Goods, Reagents, Bind on Equip Gear); `RosterbookMailRunner` auto-fills recipient/subject in the real Send Mail window, attaches items per-row or in a full batch, lets you pick a different alt, and filters by kind
- AH sniping (`RosterbookSnipe`): buys underpriced AH listings live, no desktop app needed
- Vendor sell price added as a disposal option for soulbound items in Opportunities

**Fixed**
- Name capture on realms with surnames (Forever): reads the surname from `UnitName("player")`'s second return instead of the nonexistent `C_PlayerInfo.GetSecondaryName`

## 0.6.0

**Added**
- Opportunities ("Deals") tab synced from the desktop app
- Roster list redesigned into class icon / name / level / professions / RXP / gold / mail columns
- Resizable window and draggable list/detail split

**Changed**
- Rested XP now estimates every alt's current rest, not just whoever's logged in

**Fixed**
- Rested XP could reset to 0 on logout

## 0.5.0

**Added**
- Professions tab with known recipes

**Fixed**
- Broken retail profession list

## 0.4.2

**Added**
- Per-character currency tracking (expands nested currency headers, not just one level deep)

**Fixed**
- `PLAYER_LOGOUT` clobbering saved gold with a bad `GetMoney()` read
- Disabled login-queue icon re-showing itself

## 0.4.1

**Fixed**
- In-game Title casing corrected to "RosterBook"

## 0.4.0

**Changed**
- Renamed the product from Alt Ledger to RosterBook (addon folders/files, Lua globals, SavedVariables keys, slash command `/rb`, desktop app id/title, web UI text, CI/release workflows, repo itself) after finding an unrelated CurseForge addon already using "Alt Ledger"
