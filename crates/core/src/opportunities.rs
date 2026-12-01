//! What to do with the junk already sitting in your bags and bank: sell to
//! a vendor, sell on the AH, or disenchant and sell the mats — whichever is
//! worth the most, shown only once we actually know a number for it.
//!
//! Scope note: this ranks items the player already owns, not the whole
//! auction house. Scanning the AH for *unowned* gear worth buying (to flip
//! or to disenchant) needs item quality/level/class data for items nobody's
//! looked at — this app has no such lookup (model data only covers items
//! the add-on has already seen client-side), so that's left for later
//! rather than guessed at here. (The in-game `RosterbookSnipe` add-on covers
//! AH-wide buying on its own, live, with no desktop-app involvement.)

use crate::ah;
use crate::ah::history::{self, History};
use crate::ah::PriceTable;
use crate::disenchant::{self, DisenchantData};
use crate::features;
use crate::model::{Character, GameData, Item};
use serde::Serialize;
use std::collections::HashMap;

/// Enum.ItemClass numeric IDs, same fallback values `RosterbookDisenchant.lua` uses.
const CLASS_WEAPON: i64 = 2;
const CLASS_ARMOR: i64 = 4;

/// Enum.ItemBind numeric IDs. A soulbound (bind-on-pickup) item can never be
/// listed on the AH, only sold to a vendor; a bind-on-equip item is still
/// tradeable (and thus AH-sellable) as long as it hasn't been worn.
const BIND_ON_PICKUP: i64 = 1;

/// How far back a price trend looks.
const TREND_WINDOW_DAYS: i64 = 14;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DisenchantOption {
    /// Expected mat value minus nothing (there's no "buy price" for an item
    /// you already own) — just the expected sale value of the mats.
    pub value: i64,
    pub confidence: &'static str,
    pub seen: i64,
}

/// How the current AH price compares to its own recent history.
#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PriceTrend {
    /// Negative means cheaper than its recent average (e.g. -22.0 = 22%
    /// below), positive means pricier.
    pub pct_vs_average: f64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ItemDisposal {
    pub character: String,
    pub realm: String,
    pub item_id: i64,
    pub item_name: String,
    pub icon: Option<u32>,
    pub quality: i64,
    pub count: i64,
    /// For the UI's icon-glyph fallback when no game picture is cached —
    /// same fields `model::Item` carries for bags/gear.
    pub class_id: Option<i64>,
    pub subclass_id: Option<i64>,
    pub equip_loc: Option<String>,
    /// What a vendor pays, in copper. Only ever `Some` for a soulbound item
    /// (the AH isn't an option for those); `None` otherwise, or when the
    /// client hasn't cached a sell price for this item locally yet.
    pub vendor_price: Option<i64>,
    pub ah_price: Option<i64>,
    /// Withheld (not zero) until there's enough price history to mean
    /// anything — see `history::rolling_average`.
    pub price_trend: Option<PriceTrend>,
    pub disenchant: Option<DisenchantOption>,
    pub best_action: &'static str,
    pub best_value: i64,
}

/// Every weapon/armor item owned across every character, ranked by the best
/// known thing to do with it. Items with no priced option at all (no AH
/// price and no disenchant prediction) are left out — nothing to rank.
pub fn rank_disposals(
    game: &GameData,
    disenchant_data: &DisenchantData,
    prices_by_realm: &HashMap<String, PriceTable>,
    history: &History,
    now: i64,
) -> Vec<ItemDisposal> {
    let mut out = Vec::new();
    let empty = PriceTable::new();
    let since = now - TREND_WINDOW_DAYS * 86_400;
    for character in &game.characters {
        let (realm, prices) = ah::resolve_realm(prices_by_realm, &character.realm).unwrap_or((character.realm.as_str(), &empty));
        for item in owned_items(character) {
            let is_soulbound = item.bind_type == Some(BIND_ON_PICKUP);
            let ah_price = (!is_soulbound).then(|| prices.get(&item.id).map(|p| p.min_buyout)).flatten();
            let vendor_price = is_soulbound.then_some(item.vendor_price).flatten();
            let price_trend = features::enabled("price_history")
                .then(|| {
                    ah_price.and_then(|price| {
                        let average = history::rolling_average(history, realm, item.id, since)?;
                        (average > 0).then(|| PriceTrend { pct_vs_average: (price - average) as f64 / average as f64 * 100.0 })
                    })
                })
                .flatten();

            let disenchant = is_disenchantable(&item).then(|| predict_value(&item, disenchant_data, prices)).flatten();

            let mut best_action = "";
            let mut best_value = i64::MIN;
            if let Some(p) = ah_price {
                best_action = "ah";
                best_value = p;
            }
            if let Some(v) = vendor_price {
                if v > best_value {
                    best_action = "vendor";
                    best_value = v;
                }
            }
            if let Some(d) = &disenchant {
                if d.value > best_value {
                    best_action = "disenchant";
                    best_value = d.value;
                }
            }
            if best_action.is_empty() {
                continue;
            }

            out.push(ItemDisposal {
                character: character.name.clone(),
                realm: character.realm.clone(),
                item_id: item.id,
                item_name: item.name.clone(),
                icon: item.icon,
                quality: item.quality,
                count: item.count,
                class_id: item.class_id,
                subclass_id: item.subclass_id,
                equip_loc: item.equip_loc.clone(),
                vendor_price,
                ah_price,
                price_trend,
                disenchant,
                best_action,
                best_value,
            });
        }
    }
    out.sort_by_key(|d| std::cmp::Reverse(d.best_value));
    out
}

/// How many rows to sync to the in-game add-on — `rows` is already sorted
/// best-first, so this just bounds the SavedVariables file (and the size of
/// every future logout/reload resave of it) regardless of roster size.
const SYNC_ROW_LIMIT: usize = 150;

/// Serializes ranked disposals as a SavedVariables-shaped Lua literal, for
/// `addon/RosterbookOpportunities` to read back in at its next login/reload —
/// the only channel from the desktop app into the game (WoW add-ons have no
/// networking API). Not a general-purpose Lua serializer, just this one shape.
pub fn to_lua_sync(rows: &[ItemDisposal], now: i64) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    writeln!(out, "RosterbookOpportunitiesDB = {{").unwrap();
    writeln!(out, "  generatedAt = {now},").unwrap();
    writeln!(out, "  rows = {{").unwrap();
    for r in rows.iter().take(SYNC_ROW_LIMIT) {
        writeln!(out, "    {{ character = {}, realm = {}, itemId = {}, itemName = {}, icon = {}, quality = {}, count = {}, classId = {}, subclassId = {}, equipLoc = {}, ahPrice = {}, vendorPrice = {}, priceTrendPct = {}, disenchantValue = {}, disenchantConfidence = {}, bestAction = {}, bestValue = {} }},",
            lua_str(&r.character),
            lua_str(&r.realm),
            r.item_id,
            lua_str(&r.item_name),
            lua_opt_num(r.icon.map(i64::from)),
            r.quality,
            r.count,
            lua_opt_num(r.class_id),
            lua_opt_num(r.subclass_id),
            lua_opt_str(r.equip_loc.as_deref()),
            lua_opt_num(r.ah_price),
            lua_opt_num(r.vendor_price),
            lua_opt_f64(r.price_trend.map(|t| t.pct_vs_average)),
            lua_opt_num(r.disenchant.as_ref().map(|d| d.value)),
            lua_opt_str(r.disenchant.as_ref().map(|d| d.confidence)),
            lua_str(r.best_action),
            r.best_value,
        ).unwrap();
    }
    writeln!(out, "  }},").unwrap();
    writeln!(out, "}}").unwrap();
    out
}

fn lua_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

fn lua_opt_str(s: Option<&str>) -> String {
    s.map(lua_str).unwrap_or_else(|| "nil".to_string())
}

fn lua_opt_num(n: Option<i64>) -> String {
    n.map(|n| n.to_string()).unwrap_or_else(|| "nil".to_string())
}

fn lua_opt_f64(n: Option<f64>) -> String {
    n.map(|n| format!("{n}")).unwrap_or_else(|| "nil".to_string())
}

fn is_disenchantable(item: &Item) -> bool {
    let Some(equip_loc) = item.equip_loc.as_deref().filter(|s| !s.is_empty()) else { return false };
    if matches!(equip_loc, "INVTYPE_BAG" | "INVTYPE_QUIVER" | "INVTYPE_AMMO") {
        return false;
    }
    matches!(item.class_id, Some(CLASS_WEAPON) | Some(CLASS_ARMOR))
}

/// No per-item level in `model::Item` (only a character-wide average), so
/// this can only ever reach exact or quality-wide predictions, never the
/// quality+level bucket — see `disenchant::predict`.
fn predict_value(item: &Item, data: &DisenchantData, prices: &PriceTable) -> Option<DisenchantOption> {
    let (yield_, confidence) = disenchant::predict(item.id, item.quality, None, data)?;
    let mut value = 0i64;
    for &(mat_id, avg_count) in &yield_.mats {
        let price = prices.get(&mat_id)?.min_buyout;
        value += (avg_count * price as f64).round() as i64;
    }
    Some(DisenchantOption { value, confidence: confidence.label(), seen: yield_.n })
}

/// Every item ID owned by any character, across bags and bank. Used to
/// bound price history to items that are actually ranked here, instead of
/// snapshotting every item the AH add-on has ever cached a price for (which
/// can be the whole auction house).
pub fn owned_item_ids(game: &GameData) -> std::collections::HashSet<i64> {
    game.characters.iter().flat_map(|c| c.bags.iter().chain(&c.bank)).flat_map(|bag| &bag.items).map(|item| item.id).collect()
}

/// Every item owned across bags and bank, counts summed by item ID (the
/// same items can be split across several bag slots).
fn owned_items(character: &Character) -> Vec<Item> {
    let mut out: HashMap<i64, Item> = HashMap::new();
    for item in character.bags.iter().chain(&character.bank).flat_map(|bag| &bag.items) {
        out.entry(item.id).and_modify(|existing| existing.count += item.count).or_insert_with(|| item.clone());
    }
    out.into_values().collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ah::PriceRecord;
    use crate::disenchant::DisenchantYield;
    use crate::model::{Bag, Xp};

    fn price(copper: i64) -> PriceRecord {
        PriceRecord { min_buyout: copper, source: "test" }
    }

    fn item(id: i64, quality: i64, class_id: Option<i64>, equip_loc: Option<&str>) -> Item {
        Item {
            slot: 0,
            id,
            count: 1,
            name: format!("Item #{id}"),
            quality,
            class_id,
            subclass_id: None,
            equip_loc: equip_loc.map(str::to_string),
            icon: None,
            slot_name: None,
            bind_type: None,
            vendor_price: None,
        }
    }

    fn character(name: &str, items: Vec<Item>) -> Character {
        Character {
            key: name.into(),
            realm: "Area 52".into(),
            name: name.into(),
            first_name: name.into(),
            surname: String::new(),
            level: 60,
            class_id: 1,
            class_name: "Warrior".into(),
            class_token: "WARRIOR".into(),
            class_color: "#fff".into(),
            race_id: 1,
            race: "Human".into(),
            gender: None,
            faction: "Alliance".into(),
            money: 0,
            xp: Xp { current: 0, max: 0, disabled: true, resting: false, rested: crate::model::Rested { saved: 0, now: 0, cap: 0, pct: 0.0 } },
            played: 0,
            played_this_level: 0,
            zone: String::new(),
            sub_zone: String::new(),
            bind_location: String::new(),
            last_logout: 0,
            health: None,
            power: None,
            item_level: None,
            equipment: Vec::new(),
            bags: vec![Bag { bag_id: 0, name: "Backpack".into(), size: 16, free: 0, items }],
            bank: Vec::new(),
            bank_visited: false,
            bank_scanned: None,
            professions: Vec::new(),
            recipes: Vec::new(),
            recipes_scanned: None,
            reputations: Vec::new(),
            currencies: Vec::new(),
            mail_count: 0,
            mail_expires: None,
        }
    }

    #[test]
    fn ranks_by_ah_price_when_theres_no_disenchant_data() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(100, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(100, price(500));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].best_action, "ah");
        assert_eq!(ranked[0].best_value, 500);
        assert!(ranked[0].disenchant.is_none());
    }

    #[test]
    fn disenchant_wins_when_its_mat_value_beats_the_ah_price() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(2851, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(2851, price(50)); // worth little on the AH as-is
        prices.insert(10938, price(1000)); // but its mat is worth a lot
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let mut dd = DisenchantData::default();
        dd.yields.insert(2851, DisenchantYield { n: 2, mats: vec![(10938, 1.5)] });

        let ranked = rank_disposals(&game, &dd, &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].best_action, "disenchant");
        assert_eq!(ranked[0].best_value, 1500);
        let d = ranked[0].disenchant.as_ref().unwrap();
        assert_eq!(d.confidence, "exact");
        assert_eq!(d.seen, 2);
    }

    #[test]
    fn skips_an_item_with_no_priced_option_at_all() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(999, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let ranked = rank_disposals(&game, &DisenchantData::default(), &HashMap::new(), &History::new(), 0);
        assert!(ranked.is_empty(), "nothing known about this item, so nothing to show");
    }

    #[test]
    fn withholds_disenchant_value_when_a_mat_has_no_price() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(2851, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(2851, price(50));
        // 10938 (the mat) intentionally left unpriced.
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let mut dd = DisenchantData::default();
        dd.yields.insert(2851, DisenchantYield { n: 2, mats: vec![(10938, 1.5)] });

        let ranked = rank_disposals(&game, &dd, &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].best_action, "ah", "falls back to the AH price since disenchant value is unknown");
        assert!(ranked[0].disenchant.is_none());
    }

    #[test]
    fn ignores_non_weapon_armor_items_for_disenchant() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(2320, 1, None, None)])], // e.g. a cloth reagent
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(2320, price(10));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let mut dd = DisenchantData::default();
        dd.quality_buckets.insert(1, DisenchantYield { n: 5, mats: vec![(10938, 1.0)] });

        let ranked = rank_disposals(&game, &dd, &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].best_action, "ah");
        assert!(ranked[0].disenchant.is_none());
    }

    #[test]
    fn sums_the_same_item_split_across_bag_slots() {
        let mut c = character("Faashri", vec![item(2851, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))]);
        c.bags.push(Bag { bag_id: 1, name: "Bag".into(), size: 16, free: 0, items: vec![item(2851, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))] });
        let game = GameData { characters: vec![c], ..Default::default() };
        let mut prices = PriceTable::new();
        prices.insert(2851, price(500));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].count, 2);
    }

    #[test]
    fn reports_price_trend_against_its_recent_average() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(100, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(100, price(80)); // currently cheap...
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);
        // ...against a recent average of 100.
        let history = History::from([(("Area 52".to_string(), 100), vec![(0, 100), (1, 100), (2, 100)])]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &history, 1_000_000);
        assert_eq!(ranked.len(), 1);
        let trend = ranked[0].price_trend.expect("enough history for a trend");
        assert_eq!(trend.pct_vs_average, -20.0);
    }

    #[test]
    fn soulbound_items_never_get_an_ah_price_but_can_sell_to_a_vendor() {
        let mut it = item(100, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"));
        it.bind_type = Some(BIND_ON_PICKUP);
        it.vendor_price = Some(42);
        let game = GameData { characters: vec![character("Faashri", vec![it])], ..Default::default() };
        let mut prices = PriceTable::new();
        prices.insert(100, price(500)); // an AH price exists, but shouldn't be used
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert!(ranked[0].ah_price.is_none(), "soulbound items aren't AH-sellable");
        assert_eq!(ranked[0].vendor_price, Some(42));
        assert_eq!(ranked[0].best_action, "vendor");
        assert_eq!(ranked[0].best_value, 42);
    }

    #[test]
    fn soulbound_item_with_no_vendor_price_falls_back_to_disenchant() {
        let mut it = item(2851, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"));
        it.bind_type = Some(BIND_ON_PICKUP);
        let game = GameData { characters: vec![character("Faashri", vec![it])], ..Default::default() };
        let mut prices = PriceTable::new();
        prices.insert(2851, price(500)); // an AH price exists, but shouldn't be used
        prices.insert(10938, price(1000));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let mut dd = DisenchantData::default();
        dd.yields.insert(2851, DisenchantYield { n: 2, mats: vec![(10938, 1.5)] });

        let ranked = rank_disposals(&game, &dd, &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert!(ranked[0].ah_price.is_none());
        assert!(ranked[0].vendor_price.is_none());
        assert_eq!(ranked[0].best_action, "disenchant");
    }

    #[test]
    fn bind_on_equip_items_stay_ah_sellable() {
        let mut it = item(100, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"));
        it.bind_type = Some(2); // Enum.ItemBind.OnEquip
        let game = GameData { characters: vec![character("Faashri", vec![it])], ..Default::default() };
        let mut prices = PriceTable::new();
        prices.insert(100, price(500));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &History::new(), 0);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].best_action, "ah");
        assert_eq!(ranked[0].ah_price, Some(500));
    }

    #[test]
    fn realm_is_carried_through_to_the_row() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(100, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(100, price(500));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &History::new(), 0);
        assert_eq!(ranked[0].realm, "Area 52");
    }

    #[test]
    fn withholds_price_trend_without_enough_history() {
        let game = GameData {
            characters: vec![character("Faashri", vec![item(100, 2, Some(CLASS_ARMOR), Some("INVTYPE_WAIST"))])],
            ..Default::default()
        };
        let mut prices = PriceTable::new();
        prices.insert(100, price(80));
        let by_realm = HashMap::from([("Area 52".to_string(), prices)]);

        let ranked = rank_disposals(&game, &DisenchantData::default(), &by_realm, &History::new(), 1_000_000);
        assert_eq!(ranked.len(), 1);
        assert!(ranked[0].price_trend.is_none());
    }

    fn sample_disposal() -> ItemDisposal {
        ItemDisposal {
            character: "Bruen".into(),
            realm: "Area 52".into(),
            item_id: 791,
            item_name: "Gnarled \"Ash\" Staff\\Oak".into(),
            icon: Some(135139),
            quality: 3,
            count: 1,
            class_id: Some(2),
            subclass_id: Some(10),
            equip_loc: Some("INVTYPE_2HWEAPON".into()),
            vendor_price: None,
            ah_price: Some(10313),
            price_trend: Some(PriceTrend { pct_vs_average: -12.5 }),
            disenchant: Some(DisenchantOption { value: 225, confidence: "exact", seen: 2 }),
            best_action: "ah",
            best_value: 10313,
        }
    }

    #[test]
    fn to_lua_sync_emits_valid_lua_that_round_trips_every_field() {
        let lua = to_lua_sync(&[sample_disposal()], 1_700_000_000);
        let vars = crate::lua::parse_saved_variables(&lua).expect("valid Lua");
        let db = &vars["RosterbookOpportunitiesDB"];
        assert_eq!(db["generatedAt"], 1_700_000_000);
        let row = &db["rows"][0];
        assert_eq!(row["character"], "Bruen");
        assert_eq!(row["realm"], "Area 52");
        assert_eq!(row["itemId"], 791);
        assert_eq!(row["itemName"], "Gnarled \"Ash\" Staff\\Oak");
        assert_eq!(row["icon"], 135139);
        assert_eq!(row["classId"], 2);
        assert_eq!(row["subclassId"], 10);
        assert_eq!(row["equipLoc"], "INVTYPE_2HWEAPON");
        assert_eq!(row["ahPrice"], 10313);
        assert!(row["vendorPrice"].is_null());
        assert_eq!(row["priceTrendPct"], -12.5);
        assert_eq!(row["disenchantValue"], 225);
        assert_eq!(row["disenchantConfidence"], "exact");
        assert_eq!(row["bestAction"], "ah");
        assert_eq!(row["bestValue"], 10313);
    }

    #[test]
    fn to_lua_sync_writes_nil_for_absent_optionals() {
        let mut d = sample_disposal();
        d.icon = None;
        d.price_trend = None;
        d.disenchant = None;
        let lua = to_lua_sync(&[d], 0);
        let vars = crate::lua::parse_saved_variables(&lua).expect("valid Lua");
        let row = &vars["RosterbookOpportunitiesDB"]["rows"][0];
        assert!(row["icon"].is_null());
        assert!(row["priceTrendPct"].is_null());
        assert!(row["disenchantValue"].is_null());
    }

    #[test]
    fn to_lua_sync_caps_the_row_count() {
        let rows: Vec<_> = (0..200).map(|i| ItemDisposal { item_id: i, ..sample_disposal() }).collect();
        let lua = to_lua_sync(&rows, 0);
        let vars = crate::lua::parse_saved_variables(&lua).expect("valid Lua");
        assert_eq!(vars["RosterbookOpportunitiesDB"]["rows"].as_array().unwrap().len(), SYNC_ROW_LIMIT);
    }

}
