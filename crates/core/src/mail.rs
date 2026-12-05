//! Bank-alt mail routing: which items sitting in a character's bags should
//! go to the account's chosen "bank alt", grouped by which character needs
//! to send them.
//!
//! Scope note: routing is keyed only on Enum.ItemClass (classId) — Trade
//! Goods, Reagents, Consumables, Gems, Recipes, Containers, Miscellaneous,
//! and bind-on-equip weapons/armor (soulbound gear can never be mailed at
//! all, so it was never a real option here). Quest Items (classId 12) are
//! deliberately left out: most are soulbound or quest-locked and can't
//! actually be mailed, so offering that kind would just silently produce
//! empty jobs.
//!
//! Trade Goods is further split by Enum.ItemSubclass (subclassId) into
//! Cloth, Leather, Metal & Stone, Herb and Elemental — the one Blizzard
//! taxonomy that's been stable since Classic (what Auctionator/TSM group by
//! too), unlike item level's client-specific tables, so this is confident
//! rather than guessed. Plain "Trade Goods" explicitly excludes those five
//! subclasses (rather than racing them on tick order) so it means *other*
//! trade goods, not a duplicate catch-all for cloth etc.
//!
//! Mailing itself always needs a player click (Send) in-game — nothing here
//! ever moves an item. This module only decides what *should* go, for the
//! desktop app's Mail view and (once synced) the in-game add-on to show.
//!
//! The in-game `RosterbookMailRunner` add-on is the single source of truth
//! for the bank alt and kind choices: it's what the player sets while
//! playing, works with no desktop app running at all, and nothing here ever
//! overwrites it. `load_rules` just reads its own `RosterbookMailRunnerDB`
//! SavedVariables file back in, the same way `disenchant::load_disenchant_data`
//! reads another add-on's. The desktop app is a read-mostly extension of
//! that, not a second place these choices live.

use crate::lua::parse_saved_variables;
use crate::model::{GameData, Item};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::path::Path;

/// Which character is the account's bank alt, and what gets auto-routed to
/// it. `kinds` holds `Kind::key()` strings rather than the enum itself, so
/// callers that only pass this along never need to know this module's
/// types; an unrecognized key is just ignored at plan time.
#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct MailRules {
    /// Character key (GUID) of the bank alt. `None` turns routing off.
    pub bank_alt_key: Option<String>,
    pub kinds: Vec<String>,
}

pub const DATA_FILE: &str = "RosterbookMailRunner.lua";
const VAR_NAME: &str = "RosterbookMailRunnerDB";

/// Reads `RosterbookMailRunner.lua` from a SavedVariables folder. Missing
/// file (add-on never installed, or nothing set in-game yet) → routing off,
/// not an error — same convention `disenchant::load_disenchant_data` uses.
pub fn load_rules(saved_variables_dir: &Path) -> MailRules {
    let file = saved_variables_dir.join(DATA_FILE);
    let Ok(src) = std::fs::read_to_string(&file) else { return MailRules::default() };
    let Ok(vars) = parse_saved_variables(&src) else { return MailRules::default() };
    let Some(db) = vars.get(VAR_NAME) else { return MailRules::default() };
    let bank_alt_key = db.get("bankAltKey").and_then(Value::as_str).map(str::to_string);
    // A Lua table keyed by kind name (`kinds.cloth = true`, absent rather
    // than `false` for an unticked one) always parses as a JSON object once
    // it has an entry; only an *empty* table is ambiguous with our parser's
    // array/object collapsing (same caveat `disenchant::keyed_int` guards
    // against), and that case needs no keys anyway.
    let kinds = match db.get("kinds") {
        Some(Value::Object(o)) => o.iter().filter(|(_, v)| v.as_bool() == Some(true)).map(|(k, _)| k.clone()).collect(),
        _ => Vec::new(),
    };
    MailRules { bank_alt_key, kinds }
}

/// Enum.ItemClass numeric IDs this module keys off.
const CLASS_TRADE_GOODS: i64 = 7;
const CLASS_REAGENT: i64 = 5;
const CLASS_WEAPON: i64 = 2;
const CLASS_ARMOR: i64 = 4;
const CLASS_CONSUMABLE: i64 = 0;
const CLASS_CONTAINER: i64 = 1;
const CLASS_GEM: i64 = 3;
const CLASS_RECIPE: i64 = 9;
const CLASS_MISCELLANEOUS: i64 = 15;

/// Enum.ItemSubclass IDs under Trade Goods (classId 7) this module splits
/// out into their own kind — see the module scope note above.
const SUBCLASS_CLOTH: i64 = 5;
const SUBCLASS_LEATHER: i64 = 6;
const SUBCLASS_METAL_AND_STONE: i64 = 7;
const SUBCLASS_HERB: i64 = 9;
const SUBCLASS_ELEMENTAL: i64 = 10;
const TRADE_GOODS_SPLIT_SUBCLASSES: [i64; 5] = [SUBCLASS_CLOTH, SUBCLASS_LEATHER, SUBCLASS_METAL_AND_STONE, SUBCLASS_HERB, SUBCLASS_ELEMENTAL];

/// Enum.ItemBind: bind-on-equip, same numbering `opportunities.rs` uses for
/// bind-on-pickup. Soulbound gear can never be mailed at all, so routing
/// only offers the kind that actually can be.
const BIND_ON_EQUIP: i64 = 2;

/// A coarse routing bucket, matched against an item's already-known fields
/// (no extra data needed beyond what `model::Item` already carries).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    TradeGoods,
    Reagents,
    BoeGear,
    Consumables,
    Gems,
    Recipes,
    Containers,
    Miscellaneous,
    Cloth,
    Leather,
    OreAndStone,
    Herbs,
    Elemental,
}

impl Kind {
    pub const ALL: [Kind; 13] = [
        Kind::TradeGoods,
        Kind::Reagents,
        Kind::BoeGear,
        Kind::Consumables,
        Kind::Gems,
        Kind::Recipes,
        Kind::Containers,
        Kind::Miscellaneous,
        Kind::Cloth,
        Kind::Leather,
        Kind::OreAndStone,
        Kind::Herbs,
        Kind::Elemental,
    ];

    /// The key this kind is stored and sent over the wire as — never rename
    /// once in use, it's what `settings::MailRules.kinds` persists.
    pub fn key(self) -> &'static str {
        match self {
            Kind::TradeGoods => "tradeGoods",
            Kind::Reagents => "reagents",
            Kind::BoeGear => "boeGear",
            Kind::Consumables => "consumables",
            Kind::Gems => "gems",
            Kind::Recipes => "recipes",
            Kind::Containers => "containers",
            Kind::Miscellaneous => "miscellaneous",
            Kind::Cloth => "cloth",
            Kind::Leather => "leather",
            Kind::OreAndStone => "oreAndStone",
            Kind::Herbs => "herbs",
            Kind::Elemental => "elemental",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Kind::TradeGoods => "Trade Goods",
            Kind::Reagents => "Reagents",
            Kind::BoeGear => "Bind on Equip Gear",
            Kind::Consumables => "Consumables",
            Kind::Gems => "Gems",
            Kind::Recipes => "Recipes",
            Kind::Containers => "Containers",
            Kind::Miscellaneous => "Miscellaneous",
            Kind::Cloth => "Cloth",
            Kind::Leather => "Leather",
            Kind::OreAndStone => "Ore & Stone",
            Kind::Herbs => "Herbs",
            Kind::Elemental => "Elemental",
        }
    }

    fn from_key(key: &str) -> Option<Kind> {
        Kind::ALL.into_iter().find(|k| k.key() == key)
    }

    fn matches(self, item: &Item) -> bool {
        match self {
            Kind::TradeGoods => {
                item.class_id == Some(CLASS_TRADE_GOODS)
                    && !item.subclass_id.is_some_and(|s| TRADE_GOODS_SPLIT_SUBCLASSES.contains(&s))
            }
            Kind::Reagents => item.class_id == Some(CLASS_REAGENT),
            Kind::BoeGear => {
                item.bind_type == Some(BIND_ON_EQUIP) && matches!(item.class_id, Some(CLASS_WEAPON) | Some(CLASS_ARMOR))
            }
            Kind::Consumables => item.class_id == Some(CLASS_CONSUMABLE),
            Kind::Gems => item.class_id == Some(CLASS_GEM),
            Kind::Recipes => item.class_id == Some(CLASS_RECIPE),
            Kind::Containers => item.class_id == Some(CLASS_CONTAINER),
            Kind::Miscellaneous => item.class_id == Some(CLASS_MISCELLANEOUS),
            Kind::Cloth => item.class_id == Some(CLASS_TRADE_GOODS) && item.subclass_id == Some(SUBCLASS_CLOTH),
            Kind::Leather => item.class_id == Some(CLASS_TRADE_GOODS) && item.subclass_id == Some(SUBCLASS_LEATHER),
            Kind::OreAndStone => item.class_id == Some(CLASS_TRADE_GOODS) && item.subclass_id == Some(SUBCLASS_METAL_AND_STONE),
            Kind::Herbs => item.class_id == Some(CLASS_TRADE_GOODS) && item.subclass_id == Some(SUBCLASS_HERB),
            Kind::Elemental => item.class_id == Some(CLASS_TRADE_GOODS) && item.subclass_id == Some(SUBCLASS_ELEMENTAL),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MailItem {
    pub item_id: i64,
    pub name: String,
    pub icon: Option<u32>,
    pub quality: i64,
    pub count: i64,
    /// Which routing kind this item matched (`Kind::key()`), so the in-game
    /// add-on can offer its own kind filter without re-deriving it.
    pub kind: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MailJob {
    pub character: String,
    pub realm: String,
    /// Full name of the bank alt these items should be mailed to.
    pub recipient: String,
    pub items: Vec<MailItem>,
}

/// Every character's bag items that match the player's chosen kinds,
/// grouped by sender, with the bank alt itself (and anyone with nothing to
/// send) left out. Nothing here reads the bank — only the bank alt's own
/// bags (what the player is carrying right now) can actually be mailed.
pub fn plan(game: &GameData, rules: &MailRules) -> Vec<MailJob> {
    let Some(bank_alt_key) = rules.bank_alt_key.as_deref() else { return Vec::new() };
    let Some(bank_alt) = game.characters.iter().find(|c| c.key == bank_alt_key) else { return Vec::new() };
    let kinds: Vec<Kind> = rules.kinds.iter().filter_map(|k| Kind::from_key(k)).collect();
    if kinds.is_empty() {
        return Vec::new();
    }

    let mut out = Vec::new();
    for character in &game.characters {
        if character.key == bank_alt.key {
            continue;
        }
        let mut items: HashMap<i64, MailItem> = HashMap::new();
        for item in character.bags.iter().flat_map(|b| &b.items) {
            if let Some(kind) = kinds.iter().find(|k| k.matches(item)) {
                items.entry(item.id).and_modify(|existing| existing.count += item.count).or_insert_with(|| MailItem {
                    item_id: item.id,
                    name: item.name.clone(),
                    icon: item.icon,
                    quality: item.quality,
                    count: item.count,
                    kind: kind.key().to_string(),
                });
            }
        }
        if items.is_empty() {
            continue;
        }
        let mut items: Vec<MailItem> = items.into_values().collect();
        items.sort_by(|a, b| a.name.cmp(&b.name));
        out.push(MailJob { character: character.name.clone(), realm: character.realm.clone(), recipient: bank_alt.name.clone(), items });
    }
    out.sort_by(|a, b| a.character.cmp(&b.character));
    out
}

/// How many jobs to sync to the in-game add-on — same purpose as
/// `opportunities::SYNC_ROW_LIMIT`, bounding the SavedVariables file
/// regardless of roster size. A job per character, so the roster itself is
/// already the natural bound; this is just a safety cap.
const SYNC_JOB_LIMIT: usize = 60;

/// Serializes a mail plan as a SavedVariables-shaped Lua literal, for
/// `addon/RosterbookMail` to read back in at its next login/reload.
pub fn to_lua_sync(jobs: &[MailJob], now: i64) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    writeln!(out, "RosterbookMailDB = {{").unwrap();
    writeln!(out, "  generatedAt = {now},").unwrap();
    writeln!(out, "  jobs = {{").unwrap();
    for j in jobs.iter().take(SYNC_JOB_LIMIT) {
        writeln!(out, "    {{ character = {}, realm = {}, recipient = {}, items = {{", lua_str(&j.character), lua_str(&j.realm), lua_str(&j.recipient)).unwrap();
        for i in &j.items {
            writeln!(
                out,
                "      {{ itemId = {}, name = {}, icon = {}, quality = {}, count = {}, kind = {} }},",
                i.item_id,
                lua_str(&i.name),
                lua_opt_num(i.icon.map(i64::from)),
                i.quality,
                i.count,
                lua_str(&i.kind)
            )
            .unwrap();
        }
        writeln!(out, "    }} }},").unwrap();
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

fn lua_opt_num(n: Option<i64>) -> String {
    n.map(|n| n.to_string()).unwrap_or_else(|| "nil".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Bag, Character, Rested, Xp};

    fn item(id: i64, name: &str, class_id: Option<i64>, bind_type: Option<i64>, count: i64) -> Item {
        Item { slot: 0, id, count, name: name.into(), quality: 1, class_id, subclass_id: None, equip_loc: None, icon: None, slot_name: None, bind_type, vendor_price: None }
    }

    fn trade_good(id: i64, name: &str, subclass_id: Option<i64>, count: i64) -> Item {
        Item { subclass_id, ..item(id, name, Some(CLASS_TRADE_GOODS), None, count) }
    }

    fn character(key: &str, name: &str, items: Vec<Item>) -> Character {
        Character {
            key: key.into(),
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
            xp: Xp { current: 0, max: 0, disabled: true, resting: false, rested: Rested { saved: 0, now: 0, cap: 0, pct: 0.0 } },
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

    fn rules(bank_alt_key: &str, kinds: &[&str]) -> MailRules {
        MailRules { bank_alt_key: Some(bank_alt_key.into()), kinds: kinds.iter().map(|s| s.to_string()).collect() }
    }

    #[test]
    fn no_bank_alt_chosen_means_no_jobs() {
        let game = GameData { characters: vec![character("a", "Alt1", vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 5)])], ..Default::default() };
        let plan = plan(&game, &MailRules::default());
        assert!(plan.is_empty());
    }

    #[test]
    fn no_kinds_ticked_means_no_jobs() {
        let game = GameData {
            characters: vec![
                character("bank", "BankAlt", vec![]),
                character("a", "Alt1", vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 5)]),
            ],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &[]));
        assert!(plan.is_empty());
    }

    #[test]
    fn routes_trade_goods_from_other_characters_to_the_bank_alt() {
        let game = GameData {
            characters: vec![
                character("bank", "BankAlt", vec![]),
                character("a", "Alt1", vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 5)]),
            ],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["tradeGoods"]));
        assert_eq!(plan.len(), 1);
        assert_eq!(plan[0].character, "Alt1");
        assert_eq!(plan[0].recipient, "BankAlt");
        assert_eq!(plan[0].items[0].count, 5);
    }

    #[test]
    fn the_bank_alt_never_gets_a_job_for_its_own_items() {
        let game = GameData { characters: vec![character("bank", "BankAlt", vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 5)])], ..Default::default() };
        let plan = plan(&game, &rules("bank", &["tradeGoods"]));
        assert!(plan.is_empty());
    }

    #[test]
    fn sums_the_same_item_split_across_bag_slots() {
        let mut c = character("a", "Alt1", vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 5)]);
        c.bags.push(Bag { bag_id: 1, name: "Bag".into(), size: 16, free: 0, items: vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 3)] });
        let game = GameData { characters: vec![character("bank", "BankAlt", vec![]), c], ..Default::default() };
        let plan = plan(&game, &rules("bank", &["tradeGoods"]));
        assert_eq!(plan[0].items.len(), 1);
        assert_eq!(plan[0].items[0].count, 8);
    }

    #[test]
    fn boe_gear_kind_only_matches_bind_on_equip_weapons_and_armor() {
        let game = GameData {
            characters: vec![
                character("bank", "BankAlt", vec![]),
                character(
                    "a",
                    "Alt1",
                    vec![
                        item(1, "BoE Sword", Some(CLASS_WEAPON), Some(BIND_ON_EQUIP), 1),
                        item(2, "Soulbound Sword", Some(CLASS_WEAPON), Some(1), 1),
                        item(3, "BoE Potion", Some(0), Some(BIND_ON_EQUIP), 1),
                    ],
                ),
            ],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["boeGear"]));
        assert_eq!(plan[0].items.len(), 1);
        assert_eq!(plan[0].items[0].name, "BoE Sword");
    }

    #[test]
    fn routes_each_new_kind_by_class_id() {
        let game = GameData {
            characters: vec![
                character("bank", "BankAlt", vec![]),
                character(
                    "a",
                    "Alt1",
                    vec![
                        item(1, "Minor Healing Potion", Some(CLASS_CONSUMABLE), None, 1),
                        item(2, "Flawless Draenite", Some(CLASS_GEM), None, 1),
                        item(3, "Pattern: Fur Lined Boots", Some(CLASS_RECIPE), None, 1),
                        item(4, "Small Bag", Some(CLASS_CONTAINER), None, 1),
                        item(5, "Handful of Cinders", Some(CLASS_MISCELLANEOUS), None, 1),
                    ],
                ),
            ],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["consumables", "gems", "recipes", "containers", "miscellaneous"]));
        assert_eq!(plan.len(), 1);
        let kinds: Vec<&str> = plan[0].items.iter().map(|i| i.kind.as_str()).collect();
        assert!(kinds.contains(&"consumables"));
        assert!(kinds.contains(&"gems"));
        assert!(kinds.contains(&"recipes"));
        assert!(kinds.contains(&"containers"));
        assert!(kinds.contains(&"miscellaneous"));
    }

    #[test]
    fn routes_each_trade_goods_subcategory_by_subclass_id() {
        let game = GameData {
            characters: vec![
                character("bank", "BankAlt", vec![]),
                character(
                    "a",
                    "Alt1",
                    vec![
                        trade_good(1, "Linen Cloth", Some(SUBCLASS_CLOTH), 5),
                        trade_good(2, "Light Leather", Some(SUBCLASS_LEATHER), 5),
                        trade_good(3, "Copper Ore", Some(SUBCLASS_METAL_AND_STONE), 5),
                        trade_good(4, "Peacebloom", Some(SUBCLASS_HERB), 5),
                        trade_good(5, "Fire Oil", Some(SUBCLASS_ELEMENTAL), 5),
                    ],
                ),
            ],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["cloth", "leather", "oreAndStone", "herbs", "elemental"]));
        assert_eq!(plan.len(), 1);
        let kinds: Vec<&str> = plan[0].items.iter().map(|i| i.kind.as_str()).collect();
        assert!(kinds.contains(&"cloth"));
        assert!(kinds.contains(&"leather"));
        assert!(kinds.contains(&"oreAndStone"));
        assert!(kinds.contains(&"herbs"));
        assert!(kinds.contains(&"elemental"));
    }

    #[test]
    fn plain_trade_goods_excludes_the_split_subcategories() {
        let game = GameData {
            characters: vec![
                character("bank", "BankAlt", vec![]),
                character(
                    "a",
                    "Alt1",
                    vec![trade_good(1, "Linen Cloth", Some(SUBCLASS_CLOTH), 5), trade_good(2, "Some Other Trade Good", None, 3)],
                ),
            ],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["tradeGoods"]));
        assert_eq!(plan.len(), 1);
        assert_eq!(plan[0].items.len(), 1);
        assert_eq!(plan[0].items[0].name, "Some Other Trade Good");
    }

    #[test]
    fn unknown_kind_keys_are_ignored_rather_than_matching_everything() {
        let game = GameData {
            characters: vec![character("bank", "BankAlt", vec![]), character("a", "Alt1", vec![item(1, "Linen Cloth", Some(CLASS_TRADE_GOODS), None, 5)])],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["madeUpKind"]));
        assert!(plan.is_empty());
    }

    #[test]
    fn characters_with_nothing_matching_get_no_job() {
        let game = GameData {
            characters: vec![character("bank", "BankAlt", vec![]), character("a", "Alt1", vec![item(1, "A Sword", Some(CLASS_WEAPON), None, 1)])],
            ..Default::default()
        };
        let plan = plan(&game, &rules("bank", &["tradeGoods"]));
        assert!(plan.is_empty());
    }

    #[test]
    fn to_lua_sync_emits_valid_lua_that_round_trips_every_field() {
        let jobs = vec![MailJob {
            character: "Alt1".into(),
            realm: "Area 52".into(),
            recipient: "BankAlt".into(),
            items: vec![MailItem { item_id: 2320, name: "Linen Cloth".into(), icon: Some(134_441), quality: 1, count: 5, kind: "tradeGoods".into() }],
        }];
        let lua = to_lua_sync(&jobs, 1_700_000_000);
        let vars = crate::lua::parse_saved_variables(&lua).expect("valid Lua");
        let db = &vars["RosterbookMailDB"];
        assert_eq!(db["generatedAt"], 1_700_000_000);
        let job = &db["jobs"][0];
        assert_eq!(job["character"], "Alt1");
        assert_eq!(job["recipient"], "BankAlt");
        let row = &job["items"][0];
        assert_eq!(row["itemId"], 2320);
        assert_eq!(row["name"], "Linen Cloth");
        assert_eq!(row["icon"], 134_441);
        assert_eq!(row["count"], 5);
        assert_eq!(row["kind"], "tradeGoods");
    }

    #[test]
    fn to_lua_sync_caps_the_job_count() {
        let jobs: Vec<_> = (0..100)
            .map(|i| MailJob {
                character: format!("Alt{i}"),
                realm: "Area 52".into(),
                recipient: "BankAlt".into(),
                items: vec![MailItem { item_id: 1, name: "x".into(), icon: None, quality: 1, count: 1, kind: "tradeGoods".into() }],
            })
            .collect();
        let lua = to_lua_sync(&jobs, 0);
        let vars = crate::lua::parse_saved_variables(&lua).expect("valid Lua");
        assert_eq!(vars["RosterbookMailDB"]["jobs"].as_array().unwrap().len(), SYNC_JOB_LIMIT);
    }

    #[test]
    fn load_rules_reads_bank_alt_and_ticked_kinds_from_the_addons_own_file() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join(DATA_FILE),
            r#"RosterbookMailRunnerDB = { bankAltKey = "Player-6794-02A44715", kinds = { cloth = true, oreAndStone = true } }"#,
        )
        .unwrap();
        let rules = load_rules(dir.path());
        assert_eq!(rules.bank_alt_key.as_deref(), Some("Player-6794-02A44715"));
        let mut kinds = rules.kinds;
        kinds.sort();
        assert_eq!(kinds, vec!["cloth", "oreAndStone"]);
    }

    #[test]
    fn load_rules_defaults_to_routing_off_when_the_addon_file_is_missing() {
        let dir = tempfile::tempdir().unwrap();
        let rules = load_rules(dir.path());
        assert_eq!(rules, MailRules::default());
    }

    #[test]
    fn load_rules_handles_an_empty_kinds_table() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(DATA_FILE), r#"RosterbookMailRunnerDB = { bankAltKey = "bank", kinds = {} }"#).unwrap();
        let rules = load_rules(dir.path());
        assert_eq!(rules.bank_alt_key.as_deref(), Some("bank"));
        assert!(rules.kinds.is_empty());
    }
}
