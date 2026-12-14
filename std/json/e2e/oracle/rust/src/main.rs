//! Rust serde_json side of std/json/e2e: the same types and values as
//! ../../app/src/main.pion; prints `<id>\t<json>` for every encode case and
//! `<id>\t<ok|err> ...` for the decode table (see ../README.md).
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Serialize, Deserialize)]
struct Item {
    #[serde(rename = "item-id")]
    id: i64,
    name: String,
    tags: Vec<String>,
    qty: i32,
    note: Option<String>,
    score: f64,
}

#[derive(Serialize, Deserialize)]
enum Shape {
    #[serde(rename = "circle")]
    Circle(f64),
    Rect(f64, f64),
    Empty,
}

#[derive(Serialize, Deserialize)]
enum Tree {
    Leaf(i32),
    Node(Vec<Tree>),
}

#[derive(Serialize, Deserialize)]
struct Page<T> {
    items: Vec<T>,
    next: Option<String>,
    total: u64,
}

#[derive(Serialize, Deserialize, Clone)]
enum Res<T> {
    Good(T),
    Bad(String, i32),
    Nothing,
}

#[derive(Serialize, Deserialize)]
struct Misc {
    xs: Vec<Option<i64>>,
    m: BTreeMap<String, i32>,
    pair: (i32, String),
    flag: bool,
    big: u64,
    small: i8,
    ch: char,
    grid: Vec<Vec<i32>>,
    res: Res<Item>,
}

#[derive(Serialize, Deserialize)]
struct F {
    v: f64,
}

fn default_port() -> i32 {
    8080
}

#[derive(Serialize, Deserialize)]
struct Conf {
    #[serde(rename = "listen-addr")]
    addr: String,
    #[serde(default = "default_port")]
    port: i32,
    #[serde(skip)]
    #[allow(dead_code)]
    cache: Vec<String>,
    verbose: Option<bool>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct User {
    user_id: i32,
    #[serde(rename = "NAME")]
    display_name: String,
    http_url: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
struct Kb {
    a_b: i32,
    #[serde(rename = "x")]
    c_d: i32,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
struct CLower {
    user_id: i32,
}

#[derive(Serialize)]
#[serde(rename_all = "UPPERCASE")]
struct CUpper {
    user_id: i32,
}

#[derive(Serialize)]
#[serde(rename_all = "PascalCase")]
struct CPascal {
    user_id: i32,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
struct CSnake {
    user_id: i32,
}

#[derive(Serialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
struct CScreaming {
    user_id: i32,
}

#[derive(Serialize)]
#[serde(rename_all = "SCREAMING-KEBAB-CASE")]
struct CScreamingKebab {
    user_id: i32,
}

#[derive(Serialize, Deserialize)]
struct Msg {
    id: i32,
    text: String,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Ev {
    MessageCreated(Msg),
    Ping,
    Meta(BTreeMap<String, i32>),
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "t", content = "c", rename_all = "SCREAMING_SNAKE_CASE")]
enum Adj {
    Unit,
    One(i32),
    Pair(String, bool),
    Obj(Msg),
}

#[derive(Serialize, Deserialize)]
struct Holder<T> {
    v: T,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind")]
enum G<T> {
    Wrap(Holder<T>),
    Empty,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "k", content = "v")]
enum GA<T> {
    A(T),
    B(T, i32),
    N,
}

#[derive(Serialize, Deserialize)]
struct InAdj {
    ev: Adj,
}

impl Clone for Item {
    fn clone(&self) -> Self {
        Item { id: self.id, name: self.name.clone(), tags: self.tags.clone(), qty: self.qty, note: self.note.clone(), score: self.score }
    }
}

fn item(id: i64, name: &str, note: Option<&str>) -> Item {
    Item { id, name: name.into(), tags: vec!["a".into(), "b".into()], qty: 3, note: note.map(|s| s.into()), score: 0.25 }
}

fn emit(id: &str, s: String) {
    println!("{}\t{}", id, s);
}

fn j<T: Serialize>(v: &T) -> String {
    serde_json::to_string(v).unwrap()
}

fn misc(res: Res<Item>) -> Misc {
    let mut m = BTreeMap::new();
    m.insert("a".to_string(), 1);
    m.insert("b".to_string(), -2);
    Misc {
        xs: vec![Some(1), None, Some(-3)],
        m,
        pair: (5, "five".into()),
        flag: true,
        big: u64::MAX,
        small: -128,
        ch: '\u{4e2d}',
        grid: vec![vec![1, 2], vec![], vec![3]],
        res,
    }
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("dec") {
        dec();
        return;
    }
    if std::env::args().nth(1).as_deref() == Some("floats") {
        floats();
        return;
    }
    emit("item_basic", j(&item(7, "widget", None)));
    emit("item_escapes", j(&item(-9007199254740993, "q\"b\\s\n\t\r\x01\x1f/\u{e9}\u{4e2d}\u{1F600}\u{E0A9}", Some("note"))));
    emit("shape_circle", j(&Shape::Circle(0.5)));
    emit("shape_rect", j(&Shape::Rect(1.0, 2.5)));
    emit("shape_empty", j(&Shape::Empty));
    emit("tree", j(&Tree::Node(vec![Tree::Leaf(1), Tree::Node(vec![Tree::Leaf(-2)]), Tree::Node(vec![])])));
    emit("page", j(&Page { items: vec![item(1, "x", None), item(2, "y", Some(""))], next: Some("cursor=2".into()), total: 2 }));
    emit("misc", j(&misc(Res::Good(item(3, "z", None)))));
    emit("res_bad", j(&misc(Res::Bad("e".into(), 2))));
    emit("res_nothing", j(&misc(Res::Nothing)));
    emit("conf", j(&Conf { addr: "0.0.0.0".into(), port: 1, cache: vec!["x".into()], verbose: Some(false) }));
    let a = std::hint::black_box(0.1f64);
    let b = std::hint::black_box(0.2f64);
    let fs: Vec<(&str, f64)> = vec![
        ("f_0_1", 0.1), ("f_third", 1.0 / std::hint::black_box(3.0)), ("f_sum", a + b), ("f_123", 123.456),
        ("f_3", 3.0), ("f_neg0", -0.0), ("f_1e15", 1.0e15), ("f_1e16", 1.0e16), ("f_1e21", 1.0e21),
        ("f_1e22", 1.0e22), ("f_1e_5", 0.00001), ("f_1e_7", 1.0e-7), ("f_min_sub", 5.0e-324),
        ("f_max", 1.7976931348623157e308), ("f_min_norm", 2.2250738585072014e-308), ("f_big", 123456789012345680.0),
        ("f_2p53", 9007199254740993.0), ("f_neg", -4.35), ("f_small", 1.5e-300), ("f_sub2", 4.9e-322),
    ];
    for (id, v) in fs {
        emit(id, j(&F { v }));
    }
    emit("arr_top", j(&vec![item(4, "w", None)]));
    emit("ca_user", j(&User { user_id: 1, display_name: "x".into(), http_url: None }));
    emit("ca_user_url", j(&User { user_id: 2, display_name: "y".into(), http_url: Some("u".into()) }));
    emit("ca_kebab", j(&Kb { a_b: 1, c_d: 2 }));
    emit("ca_lower", j(&CLower { user_id: 1 }));
    emit("ca_upper", j(&CUpper { user_id: 1 }));
    emit("ca_pascal", j(&CPascal { user_id: 1 }));
    emit("ca_snake", j(&CSnake { user_id: 1 }));
    emit("ca_screaming", j(&CScreaming { user_id: 1 }));
    emit("ca_screaming_kebab", j(&CScreamingKebab { user_id: 1 }));
    emit("ca_ev_msg", j(&Ev::MessageCreated(Msg { id: 1, text: "hi".into() })));
    emit("ca_ev_ping", j(&Ev::Ping));
    let mut em = BTreeMap::new();
    em.insert("b".to_string(), 2);
    em.insert("a".to_string(), 1);
    emit("ca_ev_meta", j(&Ev::Meta(em)));
    emit("ca_ev_meta_empty", j(&Ev::Meta(BTreeMap::new())));
    emit("ca_adj_unit", j(&Adj::Unit));
    emit("ca_adj_one", j(&Adj::One(5)));
    emit("ca_adj_pair", j(&Adj::Pair("s".into(), true)));
    emit("ca_adj_obj", j(&Adj::Obj(Msg { id: 2, text: "o".into() })));
    emit("ca_adj_in", j(&InAdj { ev: Adj::One(7) }));
    emit("ca_g_wrap", j(&G::Wrap(Holder { v: 3 })));
    emit("ca_g_empty", j(&G::<i32>::Empty));
    emit("ca_ga_a", j(&GA::<String>::A("x".into())));
    emit("ca_ga_b", j(&GA::<String>::B("y".into(), 2)));
    emit("ca_ga_n", j(&GA::<String>::N));
    emit("ca_ev_arr", j(&vec![Ev::Ping, Ev::MessageCreated(Msg { id: 3, text: "t".into() })]));
}

fn res<T: Serialize>(id: &str, r: Result<T, serde_json::Error>) {
    match r {
        Ok(v) => emit(id, format!("ok {}", j(&v))),
        Err(e) => emit(id, format!("err {}", e)),
    }
}

fn dec() {
    let cases: Vec<(&str, &str, &[u8])> = vec![
        ("missing_field", "item", br#"{"item-id":1,"tags":[],"qty":2,"score":1}"#),
        ("extra_field_ignored", "item", br#"{"item-id":1,"name":"n","tags":[],"qty":2,"score":1,"x":{"y":[1,2,{}]}}"#),
        ("null_for_string", "item", br#"{"item-id":1,"name":null,"tags":[],"qty":2,"score":1}"#),
        ("dup_key", "item", br#"{"item-id":1,"item-id":2,"name":"n","tags":[],"qty":2,"score":1}"#),
        ("int_fraction", "int", b"1.5"),
        ("int_exponent", "int", b"1e2"),
        ("int_overflow", "int", b"2147483648"),
        ("dbl_overflow", "f64", b"1e400"),
        ("str_lone_high", "str", br#""\ud800""#),
        ("str_bad_utf8", "str", b"\"a\xffb\""),
        ("map_dup", "map", br#"{"a":1,"a":2}"#),
        ("trailing", "int", b"1 2"),
        ("ca_ev_msg", "ev", br#"{"id":1,"type":"message_created","text":"hi"}"#),
        ("ca_ev_meta_dup", "ev", br#"{"a":2,"type":"meta","a":1}"#),
        ("ca_ev_dup_tag", "ev", br#"{"type":"ping","type":"ping"}"#),
        ("ca_ev_no_tag", "ev", br#"{"id":1,"text":"hi"}"#),
        ("ca_ev_string", "ev", br#""ping""#),
        ("ca_adj_one_rev", "adj", br#"{"c":5,"t":"ONE"}"#),
        ("ca_adj_unit_null", "adj", br#"{"c":null,"t":"UNIT"}"#),
        ("ca_adj_unit_content", "adj", br#"{"t":"UNIT","c":1}"#),
        ("ca_adj_unit_two_null", "adj", br#"{"t":"UNIT","c":null,"c":null}"#),
        ("ca_adj_unit_null_one", "adj", br#"{"t":"UNIT","c":null,"c":1}"#),
        ("ca_adj_no_content", "adj", br#"{"t":"ONE"}"#),
        ("ca_adj_dup_content", "adj", br#"{"t":"ONE","c":1,"c":2}"#),
    ];
    let at = format!("{}{}", "[".repeat(128), "]".repeat(128));
    let over = format!("{}{}", "[".repeat(129), "]".repeat(129));
    let mut cases = cases;
    cases.push(("depth_at_limit", "value", at.as_bytes()));
    cases.push(("depth_over_limit", "value", over.as_bytes()));
    for (id, kind, text) in cases {
        match kind {
            "item" => res(id, serde_json::from_slice::<Item>(text)),
            "int" => res(id, serde_json::from_slice::<i32>(text)),
            "f64" => res(id, serde_json::from_slice::<f64>(text)),
            "str" => res(id, serde_json::from_slice::<String>(text)),
            "ev" => res(id, serde_json::from_slice::<Ev>(text)),
            "adj" => res(id, serde_json::from_slice::<Adj>(text)),
            "map" => res(id, serde_json::from_slice::<std::collections::HashMap<String, i32>>(text)),
            _ => res(id, serde_json::from_slice::<serde_json::Value>(text).map(|_| "parsed")),
        }
    }
}

/// Structured float corpus (`../serde.floats.txt`): every normal power of two,
/// the doubles next to each power of ten, integer and range boundaries, then
/// seeded random bit patterns. One line per value: `<bits hex>\t<serde_json>`.
fn floats() {
    let mut out: Vec<f64> = Vec::new();
    for k in -1074..=1023 {
        let v = 2f64.powi(k);
        out.push(if k % 7 == 0 { -v } else { v });
    }
    for e in -323..=308 {
        let v: f64 = format!("1e{}", e).parse().unwrap();
        for d in [-2i64, -1, 0, 1, 2] {
            let b = (v.to_bits() as i64 + d) as u64;
            out.push(f64::from_bits(b));
        }
        let w: f64 = format!("9.999999999999999e{}", e).parse().unwrap();
        out.push(w);
    }
    for v in [f64::MAX, f64::MIN_POSITIVE, f64::EPSILON, 9007199254740992.0, 9007199254740993.0, 9007199254740994.0,
              4503599627370496.0, 1e15, 1e16, 1e17, 123456789012345680.0, 0.1, 0.2, 0.3, 1.0 / 3.0, 2.0 / 3.0] {
        out.push(v);
        out.push(f64::from_bits(v.to_bits() - 1));
        out.push(f64::from_bits(v.to_bits() + 1));
    }
    let mut s: u64 = 0x9E3779B97F4A7C15;
    for _ in 0..2000 {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        out.push(f64::from_bits(s));
    }
    for v in out {
        if v.is_finite() && v != 0.0 {
            println!("{:016x}\t{}", v.to_bits(), serde_json::to_string(&v).unwrap());
        }
    }
}
