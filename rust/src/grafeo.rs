//! Grafeo connector: an embedded property graph database written in Rust,
//! queried with Cypher.
//!
//! The database is one file on disk (or lives in memory), so there is no
//! network, no pool and no authentication: `open` takes a path.
//!
//! Wire format, the one of the Neo4j connector so a single decoder serves
//! both:
//!
//! - `sql` carries the Cypher text. Without parameters it may hold several
//!   statements separated by `;`: they run in order, the first one that fails
//!   stops the script and is the error reported, and the rows returned are
//!   those of the last one. `BEGIN`, `COMMIT` and `ROLLBACK` written as
//!   statements of their own do what the dedicated calls do.
//! - `params_json` is a JSON **object** of named parameters (`$name`).
//! - Values JSON cannot express travel as tagged objects:
//!   `{"$type": "node" | "relationship" | "path" | "date" | "localTime" |
//!   "time" | "localDateTime" | "dateTime" | "duration" | "point" | "bytes" |
//!   "float", ...}`.
//!
//! The engine tells the nodes and relationships of a result apart by type
//! (it hands them over as maps), so a map a query builds is never mistaken
//! for one, whatever its keys.

use crate::connector::DatabaseConnector;
use crate::cypher_script::{skip_block_comment, skip_line_comment, split_statements};
use crate::error::AnakiError;
use ::grafeo::{Config, Crs, DurabilityMode, GrafeoDB, Point, Session, Value};
use base64::Engine as _;
use chrono::{
    DateTime, Datelike, FixedOffset, NaiveDate, NaiveDateTime, NaiveTime, SecondsFormat, Timelike,
};
use grafeo_common::types::{
    Date, Duration as EngineDuration, LogicalType, PropertyKey, Time, Timestamp, ZonedDatetime,
};
use serde::Deserialize;
use serde_json::{Map as JsonMap, Value as JsonValue};
use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex, MutexGuard};

/// An open database and the session every call goes through.
struct State {
    session: Session,
    db: GrafeoDB,
}

type Shared = Arc<Mutex<Option<State>>>;

/// The database currently open in this process, if any.
///
/// The FFI layer builds the new connector before it drops the old one, which
/// for a file database would mean opening a file this process still holds:
/// the engine refuses that as locked. `open` closes whatever is registered
/// here first.
static ACTIVE: Mutex<Option<Shared>> = Mutex::new(None);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub struct GrafeoConnector {
    state: Shared,
}

#[derive(Debug, Deserialize)]
struct GrafeoConfig {
    /// Database file. Empty or `:memory:` opens an in-memory database.
    #[serde(default)]
    path: String,
    #[serde(default)]
    read_only: bool,
    /// Bytes the database's structures may hold. Unset keeps the engine
    /// default, three quarters of the machine's memory.
    memory_limit: Option<u64>,
    /// Milliseconds a statement may run. Unset keeps the engine default (30
    /// seconds); 0 means no limit.
    query_timeout_ms: Option<u64>,
    /// Force the write-ahead log to disk at every commit. Unset keeps the
    /// engine default, which does it at a commit once 100 ms have passed or
    /// 1000 records were written since the last time.
    #[serde(default)]
    sync_on_commit: bool,
}

fn is_memory_path(path: &str) -> bool {
    let path = path.trim();
    path.is_empty() || path == ":memory:"
}

// ─── Errors ───

/// The message and the code (`GRAFEO-Q001`) of an engine error. The engine
/// prints the code in front of the message; it travels apart, as details.
fn describe(e: &::grafeo::Error) -> (String, String) {
    let code = e.error_code().as_str();
    let text = e.to_string();
    let message = text
        .strip_prefix(code)
        .and_then(|rest| rest.strip_prefix(": "))
        .unwrap_or(&text)
        .to_string();
    (message, code.to_string())
}

/// `GRAFEO-T007`: the database was closed under the session.
const CLOSED: &str = "GRAFEO-T007";

fn map_err(e: ::grafeo::Error) -> AnakiError {
    let (message, code) = describe(&e);
    if code == CLOSED {
        let mut err = AnakiError::connection(message);
        err.details = Some(code);
        err
    } else {
        AnakiError::query(message, Some(code))
    }
}

fn txn_err(context: &str, e: ::grafeo::Error) -> AnakiError {
    let (message, code) = describe(&e);
    let mut err = AnakiError::transaction(format!("{}: {}", context, message));
    err.details = Some(code);
    err
}

fn bad_param(msg: impl Into<String>) -> AnakiError {
    AnakiError::query(format!("Invalid Grafeo parameter: {}", msg.into()), None)
}

fn bad_value(msg: impl Into<String>) -> AnakiError {
    AnakiError::query(
        format!("Failed to convert Grafeo value: {}", msg.into()),
        None,
    )
}

fn not_open() -> AnakiError {
    AnakiError::connection("Grafeo database is not open")
}

// ─── JSON -> Value (parameters) ───

fn json_to_value(v: JsonValue) -> Result<Value, AnakiError> {
    Ok(match v {
        JsonValue::Null => Value::Null,
        JsonValue::Bool(b) => Value::Bool(b),
        JsonValue::Number(n) => {
            if let Some(i) = n.as_i64() {
                Value::Int64(i)
            } else if n.is_u64() {
                return Err(bad_param(format!(
                    "integer {} does not fit in a 64-bit signed integer",
                    n
                )));
            } else if let Some(f) = n.as_f64() {
                Value::Float64(f)
            } else {
                return Err(bad_param(format!("unsupported number {}", n)));
            }
        }
        JsonValue::String(s) => Value::from(s),
        JsonValue::Array(items) => Value::List(
            items
                .into_iter()
                .map(json_to_value)
                .collect::<Result<Vec<_>, _>>()?
                .into(),
        ),
        JsonValue::Object(map) => match map.get("$type") {
            Some(JsonValue::String(tag)) => tagged_to_value(tag, &map)?,
            Some(_) => return Err(bad_param("\"$type\" must be a string")),
            None => {
                let mut out = BTreeMap::new();
                for (k, v) in map {
                    out.insert(PropertyKey::from(k), json_to_value(v)?);
                }
                Value::Map(Arc::new(out))
            }
        },
    })
}

fn field_str<'a>(
    map: &'a JsonMap<String, JsonValue>,
    tag: &str,
    key: &str,
) -> Result<&'a str, AnakiError> {
    map.get(key)
        .and_then(JsonValue::as_str)
        .ok_or_else(|| bad_param(format!("{} needs a string \"{}\"", tag, key)))
}

/// An integer field; one that is left out counts as 0.
fn field_i64(map: &JsonMap<String, JsonValue>, tag: &str, key: &str) -> Result<i64, AnakiError> {
    match map.get(key) {
        None | Some(JsonValue::Null) => Ok(0),
        Some(v) => v
            .as_i64()
            .ok_or_else(|| bad_param(format!("{} needs an integer \"{}\"", tag, key))),
    }
}

fn field_f64(map: &JsonMap<String, JsonValue>, tag: &str, key: &str) -> Result<f64, AnakiError> {
    map.get(key)
        .and_then(JsonValue::as_f64)
        .ok_or_else(|| bad_param(format!("{} needs a number \"{}\"", tag, key)))
}

fn parse_time(s: &str) -> Result<Time, AnakiError> {
    let t = NaiveTime::parse_from_str(s, "%H:%M:%S%.f")
        .map_err(|e| bad_param(format!("time \"{}\": {}", s, e)))?;
    Time::from_hms_nano(t.hour(), t.minute(), t.second(), t.nanosecond())
        .ok_or_else(|| bad_param(format!("time \"{}\" is out of range", s)))
}

/// Converts a tagged parameter object (`{"$type": "...", ...}`).
fn tagged_to_value(tag: &str, map: &JsonMap<String, JsonValue>) -> Result<Value, AnakiError> {
    Ok(match tag {
        "date" => {
            let s = field_str(map, tag, "value")?;
            let d = NaiveDate::parse_from_str(s, "%Y-%m-%d")
                .map_err(|e| bad_param(format!("date \"{}\": {}", s, e)))?;
            let date = Date::from_ymd(d.year(), d.month(), d.day())
                .ok_or_else(|| bad_param(format!("date \"{}\" is out of range", s)))?;
            Value::Date(date)
        }
        "localTime" => Value::Time(parse_time(field_str(map, tag, "value")?)?),
        "time" => {
            let time = parse_time(field_str(map, tag, "value")?)?;
            let secs = field_i64(map, tag, "offsetSeconds")?;
            let offset = i32::try_from(secs)
                .ok()
                .filter(|s| FixedOffset::east_opt(*s).is_some())
                .ok_or_else(|| bad_param(format!("time offset {}s is out of range", secs)))?;
            Value::Time(time.with_offset(offset))
        }
        // A wall clock without a zone. The engine keeps microseconds.
        "localDateTime" => {
            let s = field_str(map, tag, "value")?;
            let naive = NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f")
                .map_err(|e| bad_param(format!("local date-time \"{}\": {}", s, e)))?;
            Value::Timestamp(Timestamp::from_micros(naive.and_utc().timestamp_micros()))
        }
        // An instant with its offset. The engine has no named zones, so a
        // "zoneId" is not stored: the offset already in the value is.
        "dateTime" => {
            let s = field_str(map, tag, "value")?;
            let dt = DateTime::parse_from_rfc3339(s)
                .map_err(|e| bad_param(format!("date-time \"{}\": {}", s, e)))?;
            Value::ZonedDatetime(ZonedDatetime::from_timestamp_offset(
                Timestamp::from_micros(dt.timestamp_micros()),
                dt.offset().local_minus_utc(),
            ))
        }
        "duration" => {
            // The engine counts the time part in nanoseconds.
            let seconds = field_i64(map, tag, "seconds")?;
            let nanoseconds = field_i64(map, tag, "nanoseconds")?;
            let nanos = seconds
                .checked_mul(1_000_000_000)
                .and_then(|n| n.checked_add(nanoseconds))
                .ok_or_else(|| bad_param("duration is out of range"))?;
            Value::Duration(EngineDuration::new(
                field_i64(map, tag, "months")?,
                field_i64(map, tag, "days")?,
                nanos,
            ))
        }
        "point" => {
            let srid = field_i64(map, tag, "srid")?;
            let crs = Crs::from_srid(srid)
                .ok_or_else(|| bad_param(format!("point srid {} is not supported", srid)))?;
            let z = match map.get("z") {
                None | Some(JsonValue::Null) => None,
                Some(_) => Some(field_f64(map, tag, "z")?),
            };
            let point = Point::new(crs, field_f64(map, tag, "x")?, field_f64(map, tag, "y")?, z)
                .map_err(|e| bad_param(format!("point: {}", e)))?;
            Value::Point(point)
        }
        "bytes" => {
            let s = field_str(map, tag, "base64")?;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(s)
                .map_err(|e| bad_param(format!("bytes are not valid base64: {}", e)))?;
            Value::from(bytes)
        }
        "float" => Value::Float64(match field_str(map, tag, "value")? {
            "NaN" => f64::NAN,
            "Infinity" => f64::INFINITY,
            "-Infinity" => f64::NEG_INFINITY,
            other => {
                return Err(bad_param(format!(
                    "float \"{}\" is not NaN, Infinity or -Infinity",
                    other
                )))
            }
        }),
        "node" | "relationship" | "path" => {
            return Err(bad_param(format!(
                "a {} cannot be passed as a parameter; pass its id or its properties",
                tag
            )))
        }
        other => {
            return Err(bad_param(format!(
                "unknown \"$type\" \"{}\" (a plain map cannot have a \"$type\" key)",
                other
            )))
        }
    })
}

type Params = HashMap<String, Value>;

/// Parses the parameters of one statement. An empty string, `null`, `{}` and
/// `[]` all mean "no parameters"; a non-empty array is rejected because
/// Cypher parameters are named.
fn parse_params(params_json: &str) -> Result<Params, AnakiError> {
    let trimmed = params_json.trim();
    if trimmed.is_empty() {
        return Ok(Params::new());
    }
    let value: JsonValue = serde_json::from_str(trimmed)
        .map_err(|e| AnakiError::query("Failed to parse parameters", Some(e.to_string())))?;
    params_from_value(value)
}

fn params_from_value(value: JsonValue) -> Result<Params, AnakiError> {
    match value {
        JsonValue::Null => Ok(Params::new()),
        JsonValue::Array(items) if items.is_empty() => Ok(Params::new()),
        JsonValue::Object(map) => map
            .into_iter()
            .map(|(k, v)| Ok((k, json_to_value(v)?)))
            .collect(),
        _ => Err(AnakiError::query(
            "Grafeo parameters must be a JSON object of named parameters, e.g. {\"id\": 1} for $id",
            None,
        )),
    }
}

// ─── Value -> JSON (results) ───

static ANY: LogicalType = LogicalType::Any;

fn tagged(tag: &str) -> JsonMap<String, JsonValue> {
    let mut map = JsonMap::new();
    map.insert("$type".to_string(), JsonValue::String(tag.to_string()));
    map
}

fn with_value(tag: &str, value: String) -> JsonMap<String, JsonValue> {
    let mut map = tagged(tag);
    map.insert("value".to_string(), JsonValue::String(value));
    map
}

fn float_to_json(f: f64) -> JsonValue {
    match serde_json::Number::from_f64(f) {
        Some(n) => JsonValue::Number(n),
        // JSON has no NaN/Infinity.
        None => {
            let text = if f.is_nan() {
                "NaN"
            } else if f > 0.0 {
                "Infinity"
            } else {
                "-Infinity"
            };
            JsonValue::Object(with_value("float", text.to_string()))
        }
    }
}

/// A single-precision number as the double that prints the same digits:
/// widening `0.1f32` bit for bit would give `0.10000000149011612`.
fn single_to_json(f: f32) -> JsonValue {
    float_to_json(f.to_string().parse().unwrap_or(f64::from(f)))
}

fn date_to_json(date: Date) -> JsonValue {
    let (year, month, day) = date.to_ymd();
    let text = match NaiveDate::from_ymd_opt(year, month, day) {
        Some(d) => d.format("%Y-%m-%d").to_string(),
        None => format!("{:04}-{:02}-{:02}", year, month, day),
    };
    JsonValue::Object(with_value("date", text))
}

fn time_to_json(time: &Time) -> Result<JsonValue, AnakiError> {
    let naive = NaiveTime::from_hms_nano_opt(
        time.hour(),
        time.minute(),
        time.second(),
        time.nanosecond(),
    )
    .ok_or_else(|| bad_value("time out of range"))?;
    let text = naive.format("%H:%M:%S%.f").to_string();
    Ok(JsonValue::Object(match time.offset_seconds() {
        None => with_value("localTime", text),
        Some(offset) => {
            let mut map = with_value("time", text);
            map.insert("offsetSeconds".to_string(), JsonValue::from(offset));
            map
        }
    }))
}

fn local_date_time_to_json(ts: Timestamp) -> Result<JsonValue, AnakiError> {
    let utc = DateTime::from_timestamp_micros(ts.as_micros())
        .ok_or_else(|| bad_value("local date-time out of range"))?;
    Ok(JsonValue::Object(with_value(
        "localDateTime",
        utc.naive_utc().format("%Y-%m-%dT%H:%M:%S%.f").to_string(),
    )))
}

fn date_time_to_json(zoned: &ZonedDatetime) -> Result<JsonValue, AnakiError> {
    let out_of_range = || bad_value("date-time out of range");
    let utc = DateTime::from_timestamp_micros(zoned.as_timestamp().as_micros())
        .ok_or_else(out_of_range)?;
    let offset = FixedOffset::east_opt(zoned.offset_seconds()).ok_or_else(out_of_range)?;
    Ok(JsonValue::Object(with_value(
        "dateTime",
        utc.with_timezone(&offset)
            .to_rfc3339_opts(SecondsFormat::AutoSi, false),
    )))
}

fn duration_to_json(d: &EngineDuration) -> JsonValue {
    // Same shape as the Neo4j connector: the nanosecond part is never
    // negative.
    let mut map = tagged("duration");
    map.insert("months".to_string(), JsonValue::from(d.months()));
    map.insert("days".to_string(), JsonValue::from(d.days()));
    map.insert(
        "seconds".to_string(),
        JsonValue::from(d.nanos().div_euclid(1_000_000_000)),
    );
    map.insert(
        "nanoseconds".to_string(),
        JsonValue::from(d.nanos().rem_euclid(1_000_000_000)),
    );
    JsonValue::Object(map)
}

fn point_to_json(p: &Point) -> JsonValue {
    let mut map = tagged("point");
    map.insert("srid".to_string(), JsonValue::from(p.srid()));
    map.insert("x".to_string(), float_to_json(p.x()));
    map.insert("y".to_string(), float_to_json(p.y()));
    if let Some(z) = p.z() {
        map.insert("z".to_string(), float_to_json(z));
    }
    JsonValue::Object(map)
}

fn plain(value: &Value) -> Result<JsonValue, AnakiError> {
    value_to_json(value, &ANY)
}

type EntityMap = BTreeMap<PropertyKey, Value>;

/// The engine hands a node or a relationship over as a map: its properties
/// plus these keys, which always hold the identity (a property of the same
/// name is left out by the engine).
const NODE_KEYS: [&str; 2] = ["_id", "_labels"];
const RELATIONSHIP_KEYS: [&str; 4] = ["_id", "_source", "_target", "_type"];

fn entity_id(map: &EntityMap, key: &str) -> Result<JsonValue, AnakiError> {
    match map.get(key) {
        Some(Value::Int64(id)) => Ok(JsonValue::from(*id)),
        other => Err(bad_value(format!("\"{}\" is not an id: {:?}", key, other))),
    }
}

fn properties_to_json(
    map: &EntityMap,
    reserved: &[&str],
) -> Result<JsonMap<String, JsonValue>, AnakiError> {
    let mut out = JsonMap::new();
    for (key, value) in map {
        let key: &str = key.as_ref();
        if !reserved.contains(&key) {
            out.insert(key.to_string(), plain(value)?);
        }
    }
    Ok(out)
}

fn node_to_json(map: &EntityMap) -> Result<JsonValue, AnakiError> {
    let mut labels = match map.get("_labels") {
        Some(Value::List(items)) => items
            .iter()
            .map(|label| match label {
                Value::String(s) => Ok(s.to_string()),
                other => Err(bad_value(format!("node label is not a string: {:?}", other))),
            })
            .collect::<Result<Vec<_>, _>>()?,
        other => return Err(bad_value(format!("node labels are not a list: {:?}", other))),
    };
    // The engine lists them in the order they were given; sorted, one node
    // reads the same in every result, and the same as `labels(n)`.
    labels.sort();

    let mut out = tagged("node");
    out.insert("id".to_string(), entity_id(map, "_id")?);
    out.insert("labels".to_string(), JsonValue::from(labels));
    out.insert(
        "properties".to_string(),
        JsonValue::Object(properties_to_json(map, &NODE_KEYS)?),
    );
    Ok(JsonValue::Object(out))
}

fn relationship_to_json(map: &EntityMap) -> Result<JsonValue, AnakiError> {
    let typ = match map.get("_type") {
        Some(Value::String(s)) => s.to_string(),
        other => return Err(bad_value(format!("relationship type is not a string: {:?}", other))),
    };
    let mut out = tagged("relationship");
    out.insert("id".to_string(), entity_id(map, "_id")?);
    out.insert("startNodeId".to_string(), entity_id(map, "_source")?);
    out.insert("endNodeId".to_string(), entity_id(map, "_target")?);
    out.insert("type".to_string(), JsonValue::String(typ));
    out.insert(
        "properties".to_string(),
        JsonValue::Object(properties_to_json(map, &RELATIONSHIP_KEYS)?),
    );
    Ok(JsonValue::Object(out))
}

/// The nodes and relationships along a path, which always come as their maps.
fn path_to_json(nodes: &[Value], edges: &[Value]) -> Result<JsonValue, AnakiError> {
    let mut out = tagged("path");
    out.insert(
        "nodes".to_string(),
        JsonValue::Array(
            nodes
                .iter()
                .map(|v| value_to_json(v, &LogicalType::Node))
                .collect::<Result<_, _>>()?,
        ),
    );
    out.insert(
        "relationships".to_string(),
        JsonValue::Array(
            edges
                .iter()
                .map(|v| value_to_json(v, &LogicalType::Edge))
                .collect::<Result<_, _>>()?,
        ),
    );
    Ok(JsonValue::Object(out))
}

/// Converts a value of a result. `hint` is the type the engine gives the
/// cell: it is what says that a map is a node or a relationship, at the top
/// of a column or inside a list or a map (`collect(n)`, `{friend: n}`).
fn value_to_json(value: &Value, hint: &LogicalType) -> Result<JsonValue, AnakiError> {
    let hint = match hint {
        LogicalType::Records(inner) => inner.as_ref(),
        other => other,
    };
    Ok(match value {
        Value::Null => JsonValue::Null,
        Value::Bool(b) => JsonValue::Bool(*b),
        Value::Int64(i) => JsonValue::from(*i),
        Value::Float64(f) => float_to_json(*f),
        Value::String(s) => JsonValue::String(s.to_string()),
        Value::Bytes(bytes) => {
            let mut map = tagged("bytes");
            map.insert(
                "base64".to_string(),
                JsonValue::String(base64::engine::general_purpose::STANDARD.encode(bytes)),
            );
            JsonValue::Object(map)
        }
        Value::Date(d) => date_to_json(*d),
        Value::Time(t) => time_to_json(t)?,
        Value::Timestamp(ts) => local_date_time_to_json(*ts)?,
        Value::ZonedDatetime(z) => date_time_to_json(z)?,
        Value::Duration(d) => duration_to_json(d),
        Value::Point(p) => point_to_json(p),
        Value::List(items) => {
            let mut out = Vec::with_capacity(items.len());
            for (i, item) in items.iter().enumerate() {
                let item_hint = match hint {
                    LogicalType::List(inner) => inner.as_ref(),
                    LogicalType::Tuple(types) => types.get(i).unwrap_or(&ANY),
                    _ => &ANY,
                };
                out.push(value_to_json(item, item_hint)?);
            }
            JsonValue::Array(out)
        }
        Value::Map(map) => match hint {
            LogicalType::Node => node_to_json(map)?,
            LogicalType::Edge => relationship_to_json(map)?,
            _ => {
                let mut out = JsonMap::with_capacity(map.len());
                for (key, item) in map.iter() {
                    let key: &str = key.as_ref();
                    let item_hint = match hint {
                        LogicalType::Struct(fields) => fields
                            .iter()
                            .find(|(name, _)| name == key)
                            .map_or(&ANY, |(_, t)| t),
                        LogicalType::Map { value, .. } => value.as_ref(),
                        _ => &ANY,
                    };
                    out.insert(key.to_string(), value_to_json(item, item_hint)?);
                }
                JsonValue::Object(out)
            }
        },
        Value::Vector(items) => JsonValue::Array(items.iter().map(|f| single_to_json(*f)).collect()),
        Value::Path { nodes, edges } => path_to_json(nodes, edges)?,
        // Text keeps every digit; a JSON number would round to a double.
        Value::Decimal(d) => JsonValue::String(d.to_string()),
        Value::NodeRef(id) => JsonValue::from(id.as_u64()),
        Value::EdgeRef(id) => JsonValue::from(id.as_u64()),
        // Counters read as the number they stand for.
        Value::GCounter(counts) => JsonValue::from(counts.values().sum::<u64>()),
        Value::OnCounter { pos, neg } => {
            let total = i128::from(pos.values().sum::<u64>()) - i128::from(neg.values().sum::<u64>());
            match i64::try_from(total) {
                Ok(n) => JsonValue::from(n),
                Err(_) => JsonValue::String(total.to_string()),
            }
        }
        // What this build has no shape for (an RDF term, a type a later
        // engine adds) travels as the engine prints it.
        other => JsonValue::String(other.to_string()),
    })
}

// ─── Statements ───

/// A statement that is nothing but transaction control. The engine's Cypher
/// has no such statements (its session has calls for them), so the ones a
/// script or a query editor writes are recognised here.
#[derive(Debug, PartialEq, Eq)]
enum Control {
    Begin,
    Commit,
    Rollback,
    Other,
}

fn control_of(statement: &str) -> Control {
    let bytes = statement.as_bytes();
    let mut words: Vec<String> = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() || b == b';' {
            i += 1;
        } else if bytes[i..].starts_with(b"//") {
            i = skip_line_comment(bytes, i);
        } else if bytes[i..].starts_with(b"/*") {
            i = skip_block_comment(bytes, i);
        } else if b.is_ascii_alphabetic() {
            let start = i;
            while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                i += 1;
            }
            if words.len() == 2 {
                return Control::Other;
            }
            words.push(statement[start..i].to_ascii_uppercase());
        } else {
            return Control::Other;
        }
    }
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["BEGIN"] | ["BEGIN", "TRANSACTION"] | ["START", "TRANSACTION"] => Control::Begin,
        ["COMMIT"] => Control::Commit,
        ["ROLLBACK"] => Control::Rollback,
        _ => Control::Other,
    }
}

type Rows = Vec<JsonMap<String, JsonValue>>;

/// What one call produced: the rows to return and how much it changed.
#[derive(Default)]
struct Outcome {
    rows: Rows,
    changes: u64,
}

fn outcome_of(result: &::grafeo::QueryResult) -> Result<Outcome, AnakiError> {
    let c = &result.counters;
    // "Rows affected" has no direct Cypher equivalent: the closest honest
    // number is the total of what the statement changed, as in the Neo4j
    // connector.
    let changes = c.nodes_created
        + c.nodes_deleted
        + c.edges_created
        + c.edges_deleted
        + c.properties_set
        + c.labels_added
        + c.labels_removed;

    let mut rows = Rows::with_capacity(result.row_count());
    for (r, row) in result.rows().iter().enumerate() {
        let mut map = JsonMap::with_capacity(result.columns.len());
        for (c, (name, value)) in result.columns.iter().zip(row).enumerate() {
            map.insert(name.clone(), value_to_json(value, result.cell_type(r, c))?);
        }
        rows.push(map);
    }
    // A schema statement returns no rows, only what it did
    // ("Created property index 'x'").
    if result.columns.is_empty() {
        if let Some(message) = &result.status_message {
            let mut map = JsonMap::new();
            map.insert("result".to_string(), JsonValue::String(message.clone()));
            rows.push(map);
        }
    }
    Ok(Outcome { rows, changes })
}

impl State {
    fn open(config: &GrafeoConfig) -> Result<Self, AnakiError> {
        let in_memory = is_memory_path(&config.path);
        let path = config.path.trim();
        if in_memory && config.read_only {
            return Err(AnakiError::connection(
                "An in-memory Grafeo database cannot be opened read-only",
            ));
        }
        let mut engine = if in_memory {
            Config::in_memory()
        } else if config.read_only {
            Config::read_only(path)
        } else {
            Config::persistent(path)
        };
        if let Some(bytes) = config.memory_limit {
            let bytes = usize::try_from(bytes)
                .map_err(|_| AnakiError::connection("memory_limit does not fit this platform"))?;
            engine = engine.with_memory_limit(bytes);
        }
        engine = match config.query_timeout_ms {
            None => engine,
            Some(0) => engine.without_query_timeout(),
            Some(ms) => engine.with_query_timeout(std::time::Duration::from_millis(ms)),
        };
        if config.sync_on_commit && !in_memory && !config.read_only {
            engine = engine.with_wal_durability(DurabilityMode::Sync);
        }

        let db = GrafeoDB::with_config(engine).map_err(|e| {
            let (message, code) = describe(&e);
            let mut err = AnakiError::connection(format!(
                "Failed to open Grafeo database at \"{}\": {}",
                if in_memory { ":memory:" } else { path },
                message
            ));
            err.details = Some(code);
            err
        })?;
        let session = db.session();
        Ok(State { session, db })
    }

    /// Runs `cypher`: one statement with its parameters, or, without
    /// parameters, a script of several.
    fn run(&mut self, cypher: &str, params_json: &str) -> Result<Outcome, AnakiError> {
        let params = parse_params(params_json)?;
        if !params.is_empty() {
            return self.statement(cypher, Some(params));
        }
        let statements = split_statements(cypher);
        match statements.as_slice() {
            // Nothing but blanks or comments: the engine says so itself.
            [] => self.statement(cypher, None),
            [only] => self.statement(only, None),
            script => {
                let mut total = Outcome::default();
                for statement in script {
                    let outcome = self.statement(statement, None)?;
                    total.rows = outcome.rows;
                    total.changes += outcome.changes;
                }
                Ok(total)
            }
        }
    }

    fn statement(&mut self, text: &str, params: Option<Params>) -> Result<Outcome, AnakiError> {
        let result = match params {
            Some(params) => self.session.execute_cypher_with_params(text, params),
            None => match control_of(text) {
                Control::Begin => return self.begin().map(|_| Outcome::default()),
                Control::Commit => return self.commit().map(|_| Outcome::default()),
                Control::Rollback => return self.rollback().map(|_| Outcome::default()),
                Control::Other => self.session.execute_cypher(text),
            },
        };
        outcome_of(&result.map_err(map_err)?)
    }

    /// Opens a transaction. Inside one, it opens a nested one: the engine
    /// keeps it as a savepoint, so rolling it back undoes only what came
    /// after it.
    fn begin(&mut self) -> Result<(), AnakiError> {
        self.session
            .begin_transaction()
            .map_err(|e| txn_err("Failed to begin transaction", e))
    }

    fn commit(&mut self) -> Result<(), AnakiError> {
        if !self.session.in_transaction() {
            return Err(AnakiError::transaction("No transaction in progress"));
        }
        self.session
            .commit()
            .map_err(|e| txn_err("Failed to commit", e))
    }

    fn rollback(&mut self) -> Result<(), AnakiError> {
        if !self.session.in_transaction() {
            return Err(AnakiError::transaction("No transaction in progress"));
        }
        self.session
            .rollback()
            .map_err(|e| txn_err("Failed to roll back", e))
    }

    /// Closes the database: an open transaction is rolled back, the data is
    /// written to the file and the file is released.
    fn close(self) -> Result<(), AnakiError> {
        let State { session, db } = self;
        drop(session);
        db.close().map_err(|e| {
            let (message, code) = describe(&e);
            let mut err =
                AnakiError::connection(format!("Failed to close the Grafeo database: {}", message));
            err.details = Some(code);
            err
        })
    }
}

impl GrafeoConnector {
    fn with_state<T>(
        &self,
        f: impl FnOnce(&mut State) -> Result<T, AnakiError>,
    ) -> Result<T, AnakiError> {
        let mut guard = lock(&self.state);
        f(guard.as_mut().ok_or_else(not_open)?)
    }
}

fn close_shared(shared: &Shared) -> Result<(), AnakiError> {
    match lock(shared).take() {
        Some(state) => state.close(),
        None => Ok(()),
    }
}

#[async_trait::async_trait]
impl DatabaseConnector for GrafeoConnector {
    async fn open(config_json: &str) -> Result<Self, AnakiError> {
        let config: GrafeoConfig = serde_json::from_str(config_json)
            .map_err(|e| AnakiError::connection(format!("Invalid config: {}", e)))?;

        let mut active = lock(&ACTIVE);
        if let Some(previous) = active.take() {
            // Whatever went wrong closing the other database is not this
            // open's error.
            let _ = close_shared(&previous);
        }
        let shared: Shared = Arc::new(Mutex::new(Some(State::open(&config)?)));
        *active = Some(shared.clone());
        Ok(GrafeoConnector { state: shared })
    }

    async fn close(&self) -> Result<(), AnakiError> {
        let closed = close_shared(&self.state);
        let mut active = lock(&ACTIVE);
        if active
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, &self.state))
        {
            *active = None;
        }
        closed
    }

    async fn query(&self, sql: &str, params_json: &str) -> Result<Rows, AnakiError> {
        self.with_state(|state| state.run(sql, params_json))
            .map(|outcome| outcome.rows)
    }

    /// Returns the total of what the statement (or script) changed: nodes
    /// and relationships created and deleted, properties set, labels added
    /// and removed.
    async fn execute(&self, sql: &str, params_json: &str) -> Result<u64, AnakiError> {
        self.with_state(|state| state.run(sql, params_json))
            .map(|outcome| outcome.changes)
    }

    /// Runs one statement once per parameter map, all or nothing. Returns
    /// the total of what the runs changed.
    async fn execute_batch(&self, sql: &str, params_list_json: &str) -> Result<u64, AnakiError> {
        let list: Vec<JsonValue> = serde_json::from_str(params_list_json).map_err(|e| {
            AnakiError::query("Failed to parse batch parameters", Some(e.to_string()))
        })?;
        let sets = list
            .into_iter()
            .map(params_from_value)
            .collect::<Result<Vec<Params>, AnakiError>>()?;
        if sets.is_empty() {
            return Ok(0);
        }

        self.with_state(|state| {
            // A transaction of its own, or, inside the caller's, a nested
            // one: either way a failure undoes the whole batch and nothing
            // else.
            state.begin()?;
            let mut total = 0u64;
            for params in sets {
                match state.statement(sql, Some(params)) {
                    Ok(outcome) => total += outcome.changes,
                    Err(e) => {
                        let _ = state.session.rollback();
                        return Err(e);
                    }
                }
            }
            state.commit()?;
            Ok(total)
        })
    }

    async fn begin_transaction(&self) -> Result<(), AnakiError> {
        self.with_state(State::begin)
    }

    async fn commit(&self) -> Result<(), AnakiError> {
        self.with_state(State::commit)
    }

    async fn rollback(&self) -> Result<(), AnakiError> {
        self.with_state(State::rollback)
    }

    async fn ping(&self) -> Result<bool, AnakiError> {
        self.with_state(|state| {
            state
                .session
                .execute_cypher("RETURN 1 AS ok")
                .map(|_| ())
                .map_err(map_err)
        })?;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::{BufRead, BufReader, Write};
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};

    // ─── Parameters ───

    #[test]
    fn params_accept_an_object_or_nothing() {
        for none in ["", "  ", "null", "{}", "[]"] {
            assert!(parse_params(none).unwrap().is_empty(), "{:?}", none);
        }
        assert_eq!(parse_params(r#"{"a": 1}"#).unwrap().len(), 1);
        // Cypher parameters are named: a list of values has no names.
        let e = parse_params("[1, 2]").err().unwrap();
        assert!(e.message.contains("named parameters"), "{}", e.message);
        assert!(parse_params("\"text\"").is_err());
        assert!(parse_params("{not json").is_err());
    }

    #[test]
    fn params_convert_json_values() {
        let p = parse_params(
            r#"{"n": null, "b": true, "i": -7, "f": 1.5, "s": "x", "l": [1, "a"], "m": {"k": [true]}}"#,
        )
        .unwrap();
        assert_eq!(p["n"], Value::Null);
        assert_eq!(p["b"], Value::Bool(true));
        assert_eq!(p["i"], Value::Int64(-7));
        assert_eq!(p["f"], Value::Float64(1.5));
        assert_eq!(p["s"], Value::from("x"));
        assert_eq!(
            p["l"],
            Value::List(vec![Value::Int64(1), Value::from("a")].into())
        );
        let mut inner = BTreeMap::new();
        inner.insert(
            PropertyKey::from("k".to_string()),
            Value::List(vec![Value::Bool(true)].into()),
        );
        assert_eq!(p["m"], Value::Map(Arc::new(inner)));

        // The engine's integers are 64-bit signed.
        let e = parse_params(r#"{"big": 18446744073709551615}"#).err().unwrap();
        assert!(e.message.contains("64-bit signed"), "{}", e.message);
    }

    #[test]
    fn params_convert_tagged_values() {
        let p = parse_params(
            &json!({
                "date": {"$type": "date", "value": "2024-02-29"},
                "local_time": {"$type": "localTime", "value": "13:45:10.5"},
                "time": {"$type": "time", "value": "13:45:10", "offsetSeconds": -10800},
                "local": {"$type": "localDateTime", "value": "1970-01-01T00:00:01.5"},
                "instant": {"$type": "dateTime", "value": "1970-01-01T01:00:00+01:00", "zoneId": "Europe/Paris"},
                "duration": {"$type": "duration", "months": 1, "days": 2, "seconds": 3, "nanoseconds": 4},
                "point": {"$type": "point", "srid": 4326, "x": -34.9, "y": -8.05},
                "bytes": {"$type": "bytes", "base64": "AAEC/w=="},
                "nan": {"$type": "float", "value": "NaN"},
            })
            .to_string(),
        )
        .unwrap();

        assert_eq!(p["date"], Value::Date(Date::from_ymd(2024, 2, 29).unwrap()));
        let Value::Time(t) = &p["local_time"] else { panic!("{:?}", p["local_time"]) };
        assert_eq!((t.hour(), t.minute(), t.second(), t.nanosecond()), (13, 45, 10, 500_000_000));
        assert_eq!(t.offset_seconds(), None);
        let Value::Time(t) = &p["time"] else { panic!("{:?}", p["time"]) };
        assert_eq!(t.offset_seconds(), Some(-10800));
        assert_eq!(p["local"], Value::Timestamp(Timestamp::from_micros(1_500_000)));
        // The instant, with the offset it was written in; the zone name is
        // not something the engine stores.
        let Value::ZonedDatetime(z) = &p["instant"] else { panic!("{:?}", p["instant"]) };
        assert_eq!(z.as_timestamp().as_micros(), 0);
        assert_eq!(z.offset_seconds(), 3600);
        assert_eq!(
            p["duration"],
            Value::Duration(EngineDuration::new(1, 2, 3_000_000_004))
        );
        let Value::Point(point) = &p["point"] else { panic!("{:?}", p["point"]) };
        assert_eq!((point.srid(), point.x(), point.y(), point.z()), (4326, -34.9, -8.05, None));
        assert_eq!(p["bytes"], Value::from(vec![0u8, 1, 2, 255]));
        let Value::Float64(f) = &p["nan"] else { panic!("{:?}", p["nan"]) };
        assert!(f.is_nan());
    }

    #[test]
    fn params_reject_what_cannot_be_sent() {
        for (bad, hint) in [
            (json!({"$type": 1}), "must be a string"),
            (json!({"$type": "mystery"}), "unknown \"$type\""),
            (json!({"$type": "node", "id": 1}), "cannot be passed as a parameter"),
            (json!({"$type": "relationship", "id": 1}), "cannot be passed as a parameter"),
            (json!({"$type": "path"}), "cannot be passed as a parameter"),
            (json!({"$type": "date", "value": "2024-02-30"}), "date"),
            (json!({"$type": "date"}), "needs a string \"value\""),
            (json!({"$type": "localTime", "value": "25:00:00"}), "time"),
            (json!({"$type": "time", "value": "10:00:00", "offsetSeconds": 999999}), "out of range"),
            (json!({"$type": "localDateTime", "value": "2024-02-29 10:00:00"}), "local date-time"),
            (json!({"$type": "dateTime", "value": "2024-02-29T10:00:00"}), "date-time"),
            (json!({"$type": "duration", "seconds": i64::MAX}), "out of range"),
            (json!({"$type": "duration", "days": 1.5}), "needs an integer \"days\""),
            (json!({"$type": "duration", "nanoseconds": "5"}), "needs an integer \"nanoseconds\""),
            (json!({"$type": "point", "srid": 1234, "x": 1, "y": 2}), "srid 1234"),
            (json!({"$type": "point", "srid": 4326, "x": 1}), "needs a number \"y\""),
            (json!({"$type": "bytes", "base64": "not base64!"}), "base64"),
            (json!({"$type": "float", "value": "1.5"}), "NaN, Infinity or -Infinity"),
        ] {
            let e = parse_params(&json!({"p": bad}).to_string()).err().unwrap_or_else(|| {
                panic!("{} was accepted", bad);
            });
            assert_eq!(e.code, "QUERY_ERROR");
            assert!(e.message.contains(hint), "{} -> {}", bad, e.message);
        }
        // Nested values are checked too.
        assert!(parse_params(r#"{"l": [{"$type": "mystery"}]}"#).is_err());
        assert!(parse_params(r#"{"m": {"k": {"$type": "node"}}}"#).is_err());
    }

    // ─── Values ───

    fn key(name: &str) -> PropertyKey {
        PropertyKey::from(name.to_string())
    }

    fn node_map() -> Value {
        let mut map = BTreeMap::new();
        map.insert(key("_id"), Value::Int64(7));
        map.insert(
            key("_labels"),
            Value::List(vec![Value::from("Person"), Value::from("Admin")].into()),
        );
        map.insert(key("name"), Value::from("Ana"));
        Value::Map(Arc::new(map))
    }

    #[test]
    fn a_map_is_a_node_only_where_the_engine_says_so() {
        let node = json!({
            "$type": "node", "id": 7, "labels": ["Admin", "Person"], "properties": {"name": "Ana"}
        });
        assert_eq!(value_to_json(&node_map(), &LogicalType::Node).unwrap(), node);
        // The same map in a column of plain values stays a map.
        assert_eq!(
            value_to_json(&node_map(), &LogicalType::Any).unwrap(),
            json!({"_id": 7, "_labels": ["Person", "Admin"], "name": "Ana"})
        );
        // Inside a list, a tuple and a map.
        let list = Value::List(vec![node_map(), Value::Null].into());
        assert_eq!(
            value_to_json(&list, &LogicalType::List(Box::new(LogicalType::Node))).unwrap(),
            json!([node, null])
        );
        assert_eq!(
            value_to_json(&list, &LogicalType::Tuple(vec![LogicalType::Node, LogicalType::Any]))
                .unwrap(),
            json!([node, null])
        );
        let mut holder = BTreeMap::new();
        holder.insert(key("who"), node_map());
        holder.insert(key("copy"), node_map());
        let holder = Value::Map(Arc::new(holder));
        assert_eq!(
            value_to_json(
                &holder,
                &LogicalType::Struct(vec![("who".to_string(), LogicalType::Node)])
            )
            .unwrap(),
            json!({"copy": {"_id": 7, "_labels": ["Person", "Admin"], "name": "Ana"}, "who": node})
        );
    }

    #[test]
    fn relationships_keep_their_ends() {
        let mut map = BTreeMap::new();
        map.insert(key("_id"), Value::Int64(3));
        map.insert(key("_source"), Value::Int64(1));
        map.insert(key("_target"), Value::Int64(2));
        map.insert(key("_type"), Value::from("FOLLOWS"));
        map.insert(key("since"), Value::Int64(2020));
        assert_eq!(
            value_to_json(&Value::Map(Arc::new(map)), &LogicalType::Edge).unwrap(),
            json!({
                "$type": "relationship", "id": 3, "startNodeId": 1, "endNodeId": 2,
                "type": "FOLLOWS", "properties": {"since": 2020}
            })
        );
        // A map that is not what the type promises is an error, not a guess.
        let e = value_to_json(&node_map(), &LogicalType::Edge).err().unwrap();
        assert!(e.message.contains("relationship type"), "{}", e.message);
    }

    #[test]
    fn values_json_has_no_shape_for_are_tagged() {
        let any = &LogicalType::Any;
        assert_eq!(
            value_to_json(&Value::Float64(f64::NAN), any).unwrap(),
            json!({"$type": "float", "value": "NaN"})
        );
        assert_eq!(
            value_to_json(&Value::Float64(f64::NEG_INFINITY), any).unwrap(),
            json!({"$type": "float", "value": "-Infinity"})
        );
        assert_eq!(value_to_json(&Value::Float64(1.5), any).unwrap(), json!(1.5));
        // Before 1970, with a fraction.
        assert_eq!(
            value_to_json(&Value::Timestamp(Timestamp::from_micros(-500_000)), any).unwrap(),
            json!({"$type": "localDateTime", "value": "1969-12-31T23:59:59.500"})
        );
        assert_eq!(
            value_to_json(
                &Value::ZonedDatetime(ZonedDatetime::from_timestamp_offset(
                    Timestamp::from_micros(0),
                    -10800
                )),
                any
            )
            .unwrap(),
            json!({"$type": "dateTime", "value": "1969-12-31T21:00:00-03:00"})
        );
        // The nanosecond part is never negative, as in the Neo4j connector.
        assert_eq!(
            value_to_json(&Value::Duration(EngineDuration::new(0, 0, -1)), any).unwrap(),
            json!({"$type": "duration", "months": 0, "days": 0, "seconds": -1, "nanoseconds": 999_999_999})
        );
        // Single precision reads as the digits it prints.
        assert_eq!(
            value_to_json(&Value::from(&[0.1f32, 2.0, -1.25][..]), any).unwrap(),
            json!([0.1, 2.0, -1.25])
        );
        assert_eq!(
            value_to_json(&Value::from(vec![0u8, 1, 2, 255]), any).unwrap(),
            json!({"$type": "bytes", "base64": "AAEC/w=="})
        );
    }

    // ─── Statements ───

    #[test]
    fn transaction_control_is_told_from_other_statements() {
        assert_eq!(control_of("BEGIN"), Control::Begin);
        assert_eq!(control_of("  begin transaction ;"), Control::Begin);
        assert_eq!(control_of("Start Transaction"), Control::Begin);
        assert_eq!(control_of("// note\n/* more */ Commit"), Control::Commit);
        assert_eq!(control_of("rollback;"), Control::Rollback);
        assert_eq!(control_of("ROLLBACK // done"), Control::Rollback);
        // Anything more than the bare statement goes to the engine, which
        // says what it does not support.
        assert_eq!(control_of("BEGIN TRANSACTION READ ONLY"), Control::Other);
        assert_eq!(control_of("COMMIT WORK"), Control::Other);
        assert_eq!(control_of("ROLLBACK TO SAVEPOINT a"), Control::Other);
        assert_eq!(control_of("START"), Control::Other);
        assert_eq!(control_of("COMMITTED"), Control::Other);
        assert_eq!(control_of("MATCH (n) RETURN n"), Control::Other);
        assert_eq!(control_of("RETURN 'BEGIN'"), Control::Other);
        assert_eq!(control_of("BEGIN (n)"), Control::Other);
        assert_eq!(control_of(""), Control::Other);
        assert_eq!(control_of("/* open"), Control::Other);
    }

    // ─── Against the engine ───

    fn rt() -> tokio::runtime::Runtime {
        tokio::runtime::Runtime::new().unwrap()
    }

    /// A directory of its own for one test, removed when the test ends.
    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!(
                "anaki-grafeo-{}-{}",
                name,
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Scratch(dir)
        }

        fn db(&self) -> PathBuf {
            self.0.join("graph.grafeo")
        }

        fn files(&self) -> Vec<String> {
            let mut names: Vec<String> = std::fs::read_dir(&self.0)
                .unwrap()
                .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            names
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn config(path: &Path, read_only: bool) -> String {
        json!({"path": path.to_str().unwrap(), "read_only": read_only}).to_string()
    }

    fn memory() -> String {
        json!({"path": ":memory:"}).to_string()
    }

    // Only one database can be open per process (see `ACTIVE`), so the
    // engine tests take turns.
    static TURN: Mutex<()> = Mutex::new(());

    fn engine<T>(body: impl FnOnce() -> T) -> T {
        let _turn = lock(&TURN);
        body()
    }

    fn open(config: &str) -> GrafeoConnector {
        rt().block_on(GrafeoConnector::open(config))
            .unwrap_or_else(|e| panic!("open {}: {} ({:?})", config, e.message, e.details))
    }

    fn open_err(config: &str) -> AnakiError {
        rt().block_on(GrafeoConnector::open(config)).err().expect(config)
    }

    fn q(conn: &GrafeoConnector, cypher: &str, params: JsonValue) -> Rows {
        rt().block_on(conn.query(cypher, &params.to_string()))
            .unwrap_or_else(|e| panic!("{}: {} ({:?})", cypher, e.message, e.details))
    }

    fn fail(conn: &GrafeoConnector, cypher: &str, params: JsonValue) -> AnakiError {
        rt().block_on(conn.query(cypher, &params.to_string()))
            .expect_err(cypher)
    }

    fn one(conn: &GrafeoConnector, cypher: &str, params: JsonValue) -> JsonValue {
        let mut rows = q(conn, cypher, params);
        assert_eq!(rows.len(), 1, "{}", cypher);
        JsonValue::Object(rows.remove(0))
    }

    fn exec(conn: &GrafeoConnector, cypher: &str, params: JsonValue) -> u64 {
        rt().block_on(conn.execute(cypher, &params.to_string()))
            .unwrap_or_else(|e| panic!("{}: {} ({:?})", cypher, e.message, e.details))
    }

    fn count(conn: &GrafeoConnector, label: &str) -> i64 {
        one(conn, &format!("MATCH (n:{}) RETURN count(n) AS c", label), json!({}))["c"]
            .as_i64()
            .unwrap()
    }

    fn close(conn: &GrafeoConnector) {
        rt().block_on(conn.close()).unwrap();
    }

    /// Ana follows Bia, Bia follows Caio, Ana lives in Recife. Ana is also
    /// an Admin.
    fn social(conn: &GrafeoConnector) {
        for (name, age) in [("Ana", 30), ("Bia", 25), ("Caio", 41)] {
            q(
                conn,
                "CREATE (:Person {name: $name, age: $age})",
                json!({"name": name, "age": age}),
            );
        }
        q(conn, "MATCH (p:Person {name: 'Ana'}) SET p:Admin", json!({}));
        q(conn, "CREATE (:City {name: 'Recife'})", json!({}));
        for (a, b, since) in [("Ana", "Bia", 2020), ("Bia", "Caio", 2021)] {
            q(
                conn,
                "MATCH (a:Person {name: $a}), (b:Person {name: $b}) CREATE (a)-[:FOLLOWS {since: $since}]->(b)",
                json!({"a": a, "b": b, "since": since}),
            );
        }
        q(
            conn,
            "MATCH (a:Person {name: 'Ana'}), (c:City {name: 'Recife'}) CREATE (a)-[:LIVES_IN]->(c)",
            json!({}),
        );
    }

    #[test]
    fn opens_a_file_and_keeps_the_data() {
        engine(|| {
            let scratch = Scratch::new("file");
            let conn = open(&config(&scratch.db(), false));
            assert!(rt().block_on(conn.ping()).unwrap());
            social(&conn);
            // While it is open, the write-ahead log sits beside the file.
            assert_eq!(scratch.files(), ["graph.grafeo", "graph.grafeo.wal"]);
            close(&conn);
            // A clean close leaves the one file.
            assert_eq!(scratch.files(), ["graph.grafeo"]);
            assert!(scratch.db().is_file());
            let e = rt().block_on(conn.ping()).err().unwrap();
            assert_eq!(e.code, "CONNECTION_ERROR");
            // Closing twice is fine.
            close(&conn);

            let conn = open(&config(&scratch.db(), false));
            assert_eq!(count(&conn, "Person"), 3);
            assert_eq!(
                one(&conn, "MATCH ()-[r]->() RETURN count(r) AS c", json!({}))["c"],
                3
            );
            close(&conn);
        });
    }

    #[test]
    fn the_file_can_have_any_name_and_a_new_folder() {
        engine(|| {
            let scratch = Scratch::new("names");
            let path = scratch.0.join("deeper").join("still").join("data.db");
            let conn = open(&config(&path, false));
            exec(&conn, "CREATE (:Thing)", json!({}));
            close(&conn);
            assert!(path.is_file());

            // A file that is something else is refused and left as it was.
            let other = scratch.0.join("notes.txt");
            std::fs::write(&other, "not a database").unwrap();
            let e = open_err(&config(&other, false));
            assert_eq!(e.code, "CONNECTION_ERROR");
            assert_eq!(e.details.as_deref(), Some("GRAFEO-X002"));
            assert!(e.message.contains("notes.txt"), "{}", e.message);
            assert_eq!(std::fs::read_to_string(&other).unwrap(), "not a database");
        });
    }

    #[test]
    fn opens_in_memory() {
        engine(|| {
            for cfg in [memory(), "{}".to_string(), json!({"path": "  "}).to_string()] {
                let conn = open(&cfg);
                assert_eq!(one(&conn, "RETURN 1 + 1 AS two", json!({}))["two"], 2);
                exec(&conn, "CREATE (:Gone)", json!({}));
                close(&conn);
            }
            // Nothing outlives the close.
            let conn = open(&memory());
            assert_eq!(count(&conn, "Gone"), 0);
            close(&conn);

            let e = open_err(&json!({"path": ":memory:", "read_only": true}).to_string());
            assert_eq!(e.code, "CONNECTION_ERROR");
            let e = open_err("{not json");
            assert_eq!(e.code, "CONNECTION_ERROR");
        });
    }

    #[test]
    fn read_only_reads_and_refuses_writes() {
        engine(|| {
            let scratch = Scratch::new("readonly");
            let conn = open(&config(&scratch.db(), false));
            social(&conn);
            close(&conn);

            let conn = open(&config(&scratch.db(), true));
            assert_eq!(count(&conn, "Person"), 3);
            for write in [
                "CREATE (:Person {name: 'Dani'})",
                "MATCH (p:Person) SET p.age = 1",
                "MATCH (p:Person) DETACH DELETE p",
                "CREATE INDEX p_name FOR (n:Person) ON (n.name)",
            ] {
                let e = fail(&conn, write, json!({}));
                assert_eq!(e.code, "QUERY_ERROR", "{}", write);
                assert_eq!(e.details.as_deref(), Some("GRAFEO-T003"), "{}", write);
            }
            // A transaction that only reads is allowed.
            rt().block_on(conn.begin_transaction()).unwrap();
            assert_eq!(count(&conn, "Person"), 3);
            rt().block_on(conn.commit()).unwrap();
            close(&conn);
            // Reading leaves nothing beside the file.
            assert_eq!(scratch.files(), ["graph.grafeo"]);

            // Read-only never creates a database.
            let missing = scratch.0.join("missing.grafeo");
            let e = open_err(&config(&missing, true));
            assert_eq!(e.code, "CONNECTION_ERROR");
            assert!(e.message.contains("missing.grafeo"), "{}", e.message);
            assert!(!missing.exists());
        });
    }

    #[test]
    fn opening_again_closes_what_was_open() {
        engine(|| {
            let scratch = Scratch::new("reopen");
            let first = open(&config(&scratch.db(), false));
            exec(&first, "CREATE (:Kept {n: 1})", json!({}));
            // The FFI layer opens the new connector before dropping the old
            // one: the same file must open, with what the first one wrote.
            let second = open(&config(&scratch.db(), false));
            assert_eq!(count(&second, "Kept"), 1);
            let e = fail(&first, "RETURN 1 AS x", json!({}));
            assert_eq!(e.code, "CONNECTION_ERROR");
            // Closing the stale one does not close the current one.
            close(&first);
            assert_eq!(count(&second, "Kept"), 1);
            close(&second);
        });
    }

    #[test]
    fn columns_keep_the_order_of_the_return_clause() {
        engine(|| {
            let conn = open(&memory());
            let row = one(&conn, "RETURN 1 AS zebra, 2 AS apple, 3 AS mango", json!({}));
            let keys: Vec<&String> = row.as_object().unwrap().keys().collect();
            assert_eq!(keys, ["zebra", "apple", "mango"]);
            // Without an alias a column is named after its expression.
            let row = one(&conn, "RETURN 1 + 1, 'x'", json!({}));
            let keys: Vec<&String> = row.as_object().unwrap().keys().collect();
            assert_eq!(keys, ["1 + 1", "'x'"]);
            // Two columns of one name would lose a value: the engine refuses.
            let e = fail(&conn, "RETURN 1 AS a, 2 AS a", json!({}));
            assert_eq!(e.details.as_deref(), Some("GRAFEO-Q002"));
            // No rows is an empty list, not an error.
            assert!(q(&conn, "MATCH (n:Nothing) RETURN n", json!({})).is_empty());
            close(&conn);
        });
    }

    #[test]
    fn nodes_relationships_and_paths() {
        engine(|| {
            let conn = open(&memory());
            social(&conn);

            let row = one(
                &conn,
                "MATCH (a:Person {name: 'Ana'})-[r:FOLLOWS]->(b:Person) RETURN a, r, b",
                json!({}),
            );
            let (a, r, b) = (&row["a"], &row["r"], &row["b"]);
            assert_eq!(a["$type"], "node");
            // Every label, sorted.
            assert_eq!(a["labels"], json!(["Admin", "Person"]));
            assert_eq!(a["properties"], json!({"age": 30, "name": "Ana"}));
            assert!(a["id"].is_i64(), "{}", a["id"]);
            assert_eq!(b["labels"], json!(["Person"]));
            assert_eq!(r["$type"], "relationship");
            assert_eq!(r["type"], "FOLLOWS");
            assert_eq!(r["properties"], json!({"since": 2020}));
            assert!(r["id"].is_i64(), "{}", r["id"]);
            // The ids are what ties a relationship to its nodes.
            assert_eq!(r["startNodeId"], a["id"]);
            assert_eq!(r["endNodeId"], b["id"]);

            // The ids are the ones `id()` gives, and can be sent back.
            let found = one(
                &conn,
                "MATCH (n) WHERE id(n) = $id RETURN n.name AS name, id(n) AS id",
                json!({"id": b["id"]}),
            );
            assert_eq!(found, json!({"name": "Bia", "id": b["id"]}));
            let found = one(
                &conn,
                "MATCH ()-[r]->() WHERE id(r) = $id RETURN type(r) AS type",
                json!({"id": r["id"]}),
            );
            assert_eq!(found["type"], "FOLLOWS");
            let names = q(
                &conn,
                "MATCH (n) WHERE id(n) IN $ids RETURN n.name AS name ORDER BY name",
                json!({"ids": [a["id"], b["id"]]}),
            );
            assert_eq!(names.len(), 2);

            // Walked against its direction, a relationship still starts
            // where it starts; the path lists the nodes as they were walked.
            let row = one(
                &conn,
                "MATCH p = (b:Person {name: 'Bia'})<-[r:FOLLOWS]-(a) RETURN p, r",
                json!({}),
            );
            assert_eq!(row["r"]["startNodeId"], a["id"]);
            assert_eq!(row["r"]["endNodeId"], b["id"]);
            let p = &row["p"];
            assert_eq!(p["$type"], "path");
            let walked: Vec<&JsonValue> = p["nodes"]
                .as_array()
                .unwrap()
                .iter()
                .map(|n| &n["properties"]["name"])
                .collect();
            assert_eq!(walked, ["Bia", "Ana"]);
            assert_eq!(p["relationships"], json!([row["r"]]));

            // A longer path.
            let row = one(
                &conn,
                "MATCH p = (a:Person {name: 'Ana'})-[:FOLLOWS*2]->(c) RETURN p, length(p) AS hops",
                json!({}),
            );
            assert_eq!(row["hops"], 2);
            assert_eq!(row["p"]["nodes"].as_array().unwrap().len(), 3);
            let hops = row["p"]["relationships"].as_array().unwrap();
            assert_eq!(hops.len(), 2);
            assert_eq!(hops[0]["endNodeId"], hops[1]["startNodeId"]);
            close(&conn);
        });
    }

    #[test]
    fn nodes_inside_lists_and_maps() {
        engine(|| {
            let conn = open(&memory());
            social(&conn);

            let row = one(
                &conn,
                "MATCH (n:Person) WITH n ORDER BY n.name RETURN collect(n) AS people",
                json!({}),
            );
            let people = row["people"].as_array().unwrap();
            assert_eq!(people.len(), 3);
            assert!(people.iter().all(|p| p["$type"] == "node"));
            assert_eq!(people[0]["properties"]["name"], "Ana");

            let row = one(
                &conn,
                "MATCH (a:Person {name: 'Ana'})-[r:FOLLOWS]->(b) RETURN [a, r, b] AS triple, {from: a, by: r, n: 1} AS m",
                json!({}),
            );
            let triple = row["triple"].as_array().unwrap();
            assert_eq!(triple[0]["$type"], "node");
            assert_eq!(triple[1]["$type"], "relationship");
            assert_eq!(triple[2]["$type"], "node");
            assert_eq!(row["m"]["from"], triple[0]);
            assert_eq!(row["m"]["by"], triple[1]);
            assert_eq!(row["m"]["n"], 1);

            let row = one(
                &conn,
                "MATCH p = (:Person {name: 'Ana'})-[:FOLLOWS*2]->() RETURN nodes(p) AS ns, relationships(p) AS rs",
                json!({}),
            );
            assert!(row["ns"].as_array().unwrap().iter().all(|n| n["$type"] == "node"));
            assert!(row["rs"]
                .as_array()
                .unwrap()
                .iter()
                .all(|r| r["$type"] == "relationship"));

            // A variable-length relationship is the list of its hops.
            let row = one(
                &conn,
                "MATCH (:Person {name: 'Ana'})-[r:FOLLOWS*2]->() RETURN r",
                json!({}),
            );
            assert_eq!(row["r"].as_array().unwrap().len(), 2);
            assert_eq!(row["r"][0]["$type"], "relationship");

            // Nothing matched is null, not an empty node.
            let row = one(
                &conn,
                "MATCH (a:Person {name: 'Caio'}) OPTIONAL MATCH (a)-[r:FOLLOWS]->(b) RETURN a.name AS a, r, b",
                json!({}),
            );
            assert_eq!(row, json!({"a": "Caio", "r": null, "b": null}));

            // A map a query builds is a map, whatever its keys.
            let row = one(
                &conn,
                "RETURN {_id: 1, _labels: ['x'], name: 'fake'} AS m",
                json!({}),
            );
            assert_eq!(row["m"], json!({"_id": 1, "_labels": ["x"], "name": "fake"}));
            let row = one(
                &conn,
                "MATCH (n:Person {name: 'Ana'}) RETURN properties(n) AS props, labels(n) AS labels, keys(n) AS keys",
                json!({}),
            );
            assert_eq!(
                row,
                json!({
                    "props": {"age": 30, "name": "Ana"},
                    "labels": ["Admin", "Person"],
                    "keys": ["age", "name"]
                })
            );
            close(&conn);
        });
    }

    fn typed_values() -> Vec<(&'static str, JsonValue, JsonValue)> {
        // (name, what is sent, what comes back)
        let same = |v: JsonValue| (v.clone(), v);
        let mut out = Vec::new();
        let mut add = |name: &'static str, (sent, back): (JsonValue, JsonValue)| {
            out.push((name, sent, back));
        };
        add("date", same(json!({"$type": "date", "value": "2024-02-29"})));
        add("old", same(json!({"$type": "date", "value": "0987-01-02"})));
        add("lt", same(json!({"$type": "localTime", "value": "13:45:10.123456789"})));
        add(
            "t",
            same(json!({"$type": "time", "value": "13:45:10", "offsetSeconds": -10800})),
        );
        // A date-time keeps microseconds.
        add(
            "ldt",
            (
                json!({"$type": "localDateTime", "value": "2024-02-29T13:45:10.123456789"}),
                json!({"$type": "localDateTime", "value": "2024-02-29T13:45:10.123456"}),
            ),
        );
        add(
            "dt",
            (
                json!({"$type": "dateTime", "value": "2024-02-29T13:45:10.5+01:00"}),
                json!({"$type": "dateTime", "value": "2024-02-29T13:45:10.500+01:00"}),
            ),
        );
        // A zone name is not stored: the offset is.
        add(
            "zoned",
            (
                json!({"$type": "dateTime", "value": "2024-07-01T12:00:00+02:00", "zoneId": "Europe/Paris"}),
                json!({"$type": "dateTime", "value": "2024-07-01T12:00:00+02:00"}),
            ),
        );
        add(
            "utc",
            (
                json!({"$type": "dateTime", "value": "2024-02-29T13:45:10Z"}),
                json!({"$type": "dateTime", "value": "2024-02-29T13:45:10+00:00"}),
            ),
        );
        add(
            "du",
            same(json!({"$type": "duration", "months": 14, "days": 3, "seconds": 61, "nanoseconds": 5})),
        );
        add(
            "neg",
            (
                json!({"$type": "duration", "seconds": -2, "nanoseconds": 500_000_000}),
                json!({"$type": "duration", "months": 0, "days": 0, "seconds": -2, "nanoseconds": 500_000_000}),
            ),
        );
        add("xy", same(json!({"$type": "point", "srid": 7203, "x": 1.5, "y": 2.5})));
        add("geo", same(json!({"$type": "point", "srid": 4326, "x": -34.9, "y": -8.05})));
        add(
            "xyz",
            same(json!({"$type": "point", "srid": 9157, "x": 1.0, "y": 2.0, "z": 3.0})),
        );
        add("bytes", same(json!({"$type": "bytes", "base64": "AAEC/w=="})));
        add("nan", same(json!({"$type": "float", "value": "NaN"})));
        add("inf", same(json!({"$type": "float", "value": "-Infinity"})));
        add("max", same(json!(i64::MAX)));
        add("min", same(json!(i64::MIN)));
        add("text", same(json!("ação 'quoted' \\ \u{1F600}")));
        add("flag", same(json!(true)));
        add("real", same(json!(0.1)));
        add("list", same(json!([1, "a", [true, 1.5]])));
        add(
            "map",
            same(json!({"inner": {"d": {"$type": "date", "value": "2020-01-01"}}, "k": [1, 2]})),
        );
        out
    }

    #[test]
    fn typed_values_round_trip_as_parameters() {
        engine(|| {
            let conn = open(&memory());
            for (name, sent, back) in typed_values() {
                let row = one(&conn, "RETURN $p AS p", json!({"p": sent}));
                assert_eq!(row["p"], back, "{}", name);
            }
            assert_eq!(one(&conn, "RETURN $p AS p", json!({"p": null}))["p"], json!(null));
            close(&conn);
        });
    }

    #[test]
    fn typed_values_are_stored_in_the_file() {
        engine(|| {
            let scratch = Scratch::new("types");
            let conn = open(&config(&scratch.db(), false));
            let values = typed_values();
            let fields: Vec<String> = values
                .iter()
                .map(|(name, _, _)| format!("{0}: ${0}", name))
                .collect();
            let params: JsonMap<String, JsonValue> = values
                .iter()
                .map(|(name, sent, _)| (name.to_string(), sent.clone()))
                .collect();
            exec(
                &conn,
                &format!("CREATE (:Sample {{{}}})", fields.join(", ")),
                JsonValue::Object(params),
            );
            close(&conn);

            let conn = open(&config(&scratch.db(), true));
            let node = one(&conn, "MATCH (n:Sample) RETURN n", json!({}));
            for (name, _, back) in &values {
                assert_eq!(&node["n"]["properties"][*name], back, "{}", name);
                let row = one(&conn, &format!("MATCH (n:Sample) RETURN n.{} AS v", name), json!({}));
                assert_eq!(&row["v"], back, "{}", name);
            }
            close(&conn);
        });
    }

    #[test]
    fn values_the_engine_computes() {
        engine(|| {
            let conn = open(&memory());
            let row = one(
                &conn,
                "RETURN date('2024-02-29') AS d, localtime('13:45:10') AS lt, time('13:45:10+01:00') AS t, \
                 localdatetime('2024-02-29T13:45:10') AS ldt, datetime('2024-02-29T13:45:10+01:00') AS dt, \
                 duration('P14M3DT61.000000005S') AS du, point({x: 1.5, y: 2.5}) AS xy, \
                 point({longitude: -34.9, latitude: -8.05}) AS geo",
                json!({}),
            );
            assert_eq!(
                row,
                json!({
                    "d": {"$type": "date", "value": "2024-02-29"},
                    "lt": {"$type": "localTime", "value": "13:45:10"},
                    "t": {"$type": "time", "value": "13:45:10", "offsetSeconds": 3600},
                    "ldt": {"$type": "localDateTime", "value": "2024-02-29T13:45:10"},
                    "dt": {"$type": "dateTime", "value": "2024-02-29T13:45:10+01:00"},
                    "du": {"$type": "duration", "months": 14, "days": 3, "seconds": 61, "nanoseconds": 5},
                    "xy": {"$type": "point", "srid": 7203, "x": 1.5, "y": 2.5},
                    "geo": {"$type": "point", "srid": 4326, "x": -34.9, "y": -8.05}
                })
            );
            // Now, as an instant with its offset.
            let now = one(&conn, "RETURN datetime() AS now, timestamp() AS ms", json!({}));
            assert_eq!(now["now"]["$type"], "dateTime");
            assert!(now["ms"].as_i64().unwrap() > 1_700_000_000_000);

            let row = one(
                &conn,
                "RETURN 1 / 3 AS whole, 1.0 / 4 AS real, 10 % 3 AS rest, toInteger('x') AS none, \
                 0.0 / 0.0 AS nan, [1, 2] + [3] AS list, 'a' + 'b' AS text",
                json!({}),
            );
            assert_eq!(
                row,
                json!({
                    "whole": 0, "real": 0.25, "rest": 1, "none": null,
                    "nan": {"$type": "float", "value": "NaN"},
                    "list": [1, 2, 3], "text": "ab"
                })
            );
            close(&conn);
        });
    }

    #[test]
    fn a_script_runs_statement_by_statement() {
        engine(|| {
            let conn = open(&memory());
            // The rows are those of the last statement; `execute` adds up
            // what every statement changed.
            let rows = q(
                &conn,
                "// people\nCREATE (:P {name: 'a;b'});\nCREATE (:P {name: \"c\"}); /* and */\nMATCH (p:P) RETURN p.name AS name ORDER BY name;",
                json!({}),
            );
            assert_eq!(rows.len(), 2);
            assert_eq!(rows[0]["name"], "a;b");
            // 2 nodes, 2 labels, 2 properties.
            assert_eq!(
                exec(&conn, "CREATE (:Q {n: 1}); CREATE (:Q {n: 2}); MATCH (q:Q) RETURN q", json!({})),
                6
            );

            // The first failure stops the script and is the one reported;
            // what ran before it stays.
            let e = fail(
                &conn,
                "CREATE (:R {n: 1}); CREATE (:R {n: 1 / 0}); CREATE (:R {n: 3})",
                json!({}),
            );
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(count(&conn, "R"), 1);

            // Nothing to run is the engine's own error.
            for empty in ["", "   ", "// just a note", ";;"] {
                let e = fail(&conn, empty, json!({}));
                assert_eq!(e.details.as_deref(), Some("GRAFEO-Q001"), "{:?}", empty);
            }
            // With parameters the text is one statement.
            let e = fail(&conn, "RETURN $x AS a; RETURN $x AS b", json!({"x": 1}));
            assert_eq!(e.details.as_deref(), Some("GRAFEO-Q001"));
            assert!(e.message.contains("multiple statements"), "{}", e.message);
            assert_eq!(one(&conn, "RETURN $x AS a;", json!({"x": 1}))["a"], 1);
            close(&conn);
        });
    }

    #[test]
    fn a_script_can_carry_its_own_transaction() {
        engine(|| {
            let conn = open(&memory());
            exec(&conn, "BEGIN; CREATE (:S {n: 1}); CREATE (:S {n: 2}); COMMIT", json!({}));
            assert_eq!(count(&conn, "S"), 2);

            exec(&conn, "BEGIN TRANSACTION; CREATE (:S {n: 3}); ROLLBACK;", json!({}));
            assert_eq!(count(&conn, "S"), 2);

            // A failure leaves the transaction open for the caller to end.
            let e = fail(&conn, "START TRANSACTION; CREATE (:S {n: 4}); CREATE (:S {n: 1 / 0}); COMMIT", json!({}));
            assert_eq!(e.code, "QUERY_ERROR");
            q(&conn, "ROLLBACK", json!({}));
            assert_eq!(count(&conn, "S"), 2);

            // One at a time, as a query editor sends them.
            assert!(q(&conn, "begin", json!({})).is_empty());
            exec(&conn, "CREATE (:S {n: 5})", json!({}));
            assert!(q(&conn, "commit;", json!({})).is_empty());
            assert_eq!(count(&conn, "S"), 3);

            let e = fail(&conn, "COMMIT", json!({}));
            assert_eq!(e.code, "TRANSACTION_ERROR");
            let e = fail(&conn, "ROLLBACK", json!({}));
            assert_eq!(e.code, "TRANSACTION_ERROR");
            close(&conn);
        });
    }

    #[test]
    fn transactions_commit_and_roll_back() {
        engine(|| {
            let conn = open(&memory());
            let rt = rt();

            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:T {n: 1})", json!({}));
            // Its own writes are visible to it.
            assert_eq!(count(&conn, "T"), 1);
            rt.block_on(conn.rollback()).unwrap();
            assert_eq!(count(&conn, "T"), 0);

            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:T {n: 2})", json!({}));
            rt.block_on(conn.commit()).unwrap();
            assert_eq!(count(&conn, "T"), 1);

            for e in [
                rt.block_on(conn.commit()).err().unwrap(),
                rt.block_on(conn.rollback()).err().unwrap(),
            ] {
                assert_eq!(e.code, "TRANSACTION_ERROR");
                assert!(e.message.contains("No transaction"), "{}", e.message);
            }

            // A statement that fails undoes only itself: the transaction
            // goes on.
            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:T {n: 3})", json!({}));
            fail(&conn, "UNWIND [1, 2, 0] AS d CREATE (:T {n: 10 / d})", json!({}));
            fail(&conn, "THIS IS NOT CYPHER", json!({}));
            exec(&conn, "CREATE (:T {n: 4})", json!({}));
            rt.block_on(conn.commit()).unwrap();
            assert_eq!(count(&conn, "T"), 3);
            close(&conn);
        });
    }

    #[test]
    fn a_transaction_inside_another_is_a_savepoint() {
        engine(|| {
            let conn = open(&memory());
            let rt = rt();
            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:N {n: 1})", json!({}));
            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:N {n: 2})", json!({}));
            rt.block_on(conn.rollback()).unwrap();
            // The outer one is still open, with its own work.
            assert_eq!(count(&conn, "N"), 1);
            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:N {n: 3})", json!({}));
            rt.block_on(conn.commit()).unwrap();
            assert_eq!(count(&conn, "N"), 2);
            rt.block_on(conn.rollback()).unwrap();
            assert_eq!(count(&conn, "N"), 0);
            assert!(rt.block_on(conn.rollback()).is_err());
            close(&conn);
        });
    }

    #[test]
    fn closing_discards_an_open_transaction() {
        engine(|| {
            let scratch = Scratch::new("discard");
            let conn = open(&config(&scratch.db(), false));
            exec(&conn, "CREATE (:K {n: 1})", json!({}));
            rt().block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:K {n: 2})", json!({}));
            close(&conn);

            let conn = open(&config(&scratch.db(), false));
            assert_eq!(count(&conn, "K"), 1);
            close(&conn);
        });
    }

    #[test]
    fn execute_counts_what_changed() {
        engine(|| {
            let conn = open(&memory());
            // A node, its label and two properties.
            assert_eq!(exec(&conn, "CREATE (:C {a: 1, b: 2})", json!({})), 4);
            // A property and a label.
            assert_eq!(exec(&conn, "MATCH (n:C) SET n.a = 5, n:D", json!({})), 2);
            assert_eq!(exec(&conn, "MATCH (n:C) REMOVE n:D", json!({})), 1);
            assert_eq!(exec(&conn, "MATCH (n:C) REMOVE n.b", json!({})), 1);
            // Two nodes with a label each, and the relationship.
            assert_eq!(exec(&conn, "MATCH (n:C) CREATE (n)-[:R]->(:E)", json!({})), 3);
            // Two nodes and the relationship between them.
            assert_eq!(exec(&conn, "MATCH (n:C) DETACH DELETE n", json!({})), 2);
            assert_eq!(exec(&conn, "MATCH (n:E) DELETE n", json!({})), 1);
            // Nothing matched, nothing read counts.
            assert_eq!(exec(&conn, "MATCH (n:Nope) DELETE n", json!({})), 0);
            assert_eq!(exec(&conn, "RETURN 1 AS x", json!({})), 0);
            close(&conn);
        });
    }

    fn batch(conn: &GrafeoConnector, cypher: &str, sets: JsonValue) -> Result<u64, AnakiError> {
        rt().block_on(conn.execute_batch(cypher, &sets.to_string()))
    }

    #[test]
    fn a_batch_is_all_or_nothing() {
        engine(|| {
            let conn = open(&memory());
            let insert = "CREATE (:B {n: $n, half: 10 / $n})";
            // Per run: a node, its label, two properties.
            assert_eq!(batch(&conn, insert, json!([{"n": 1}, {"n": 2}, {"n": 5}])).unwrap(), 12);
            assert_eq!(count(&conn, "B"), 3);
            assert_eq!(batch(&conn, insert, json!([])).unwrap(), 0);

            // The third run fails: the first two are undone.
            let e = batch(&conn, insert, json!([{"n": 10}, {"n": 20}, {"n": 0}])).err().unwrap();
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(count(&conn, "B"), 3);
            // And no transaction is left open behind it.
            assert!(rt().block_on(conn.rollback()).is_err());

            // A bad parameter set is found before anything runs.
            assert!(batch(&conn, insert, json!([{"n": 7}, [1]])).is_err());
            assert!(batch(&conn, insert, json!([{"n": 7}, {"n": {"$type": "mystery"}}])).is_err());
            assert!(batch(&conn, insert, json!({"n": 7})).is_err());
            assert_eq!(count(&conn, "B"), 3);
            close(&conn);
        });
    }

    #[test]
    fn a_batch_joins_the_open_transaction() {
        engine(|| {
            let conn = open(&memory());
            let rt = rt();
            let insert = "CREATE (:B {n: $n, half: 10 / $n})";

            rt.block_on(conn.begin_transaction()).unwrap();
            exec(&conn, "CREATE (:B {n: 100})", json!({}));
            // A failed batch undoes itself and nothing else.
            assert!(batch(&conn, insert, json!([{"n": 1}, {"n": 0}])).is_err());
            assert_eq!(count(&conn, "B"), 1);
            assert_eq!(batch(&conn, insert, json!([{"n": 1}, {"n": 2}])).unwrap(), 8);
            assert_eq!(count(&conn, "B"), 3);
            // The caller's rollback takes the batch with it.
            rt.block_on(conn.rollback()).unwrap();
            assert_eq!(count(&conn, "B"), 0);

            rt.block_on(conn.begin_transaction()).unwrap();
            batch(&conn, insert, json!([{"n": 1}, {"n": 2}])).unwrap();
            rt.block_on(conn.commit()).unwrap();
            assert_eq!(count(&conn, "B"), 2);
            close(&conn);
        });
    }

    #[test]
    fn errors_carry_the_engine_code() {
        engine(|| {
            let conn = open(&memory());
            let e = fail(&conn, "MATCH (n:Person RETURN n", json!({}));
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(e.details.as_deref(), Some("GRAFEO-Q001"));
            // The message is the engine's, without the code in front, and
            // points at the place.
            assert!(e.message.starts_with("syntax error"), "{}", e.message);
            assert!(e.message.contains("MATCH (n:Person RETURN n"), "{}", e.message);

            let e = fail(&conn, "RETURN $missing AS x", json!({}));
            assert_eq!(e.details.as_deref(), Some("GRAFEO-Q002"));
            let e = fail(&conn, "RETURN 1 / 0 AS x", json!({}));
            assert_eq!(e.details.as_deref(), Some("GRAFEO-Q006"));
            let e = fail(&conn, "CALL db.nothing()", json!({}));
            assert_eq!(e.code, "QUERY_ERROR");

            // A node that still has relationships.
            social(&conn);
            let e = fail(&conn, "MATCH (p:Person {name: 'Ana'}) DELETE p", json!({}));
            assert_eq!(e.details.as_deref(), Some("GRAFEO-V001"));
            assert!(e.message.contains("DETACH DELETE"), "{}", e.message);
            assert_eq!(count(&conn, "Person"), 3);

            // Parameters that are not an object never reach the engine.
            let e = rt().block_on(conn.query("RETURN 1 AS x", "[1]")).err().unwrap();
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(e.details, None);
            // The connection survives all of it.
            assert!(rt().block_on(conn.ping()).unwrap());
            close(&conn);
        });
    }

    #[test]
    fn schema_statements_and_what_lists_the_graph() {
        engine(|| {
            let conn = open(&memory());
            social(&conn);

            // A schema statement has no rows: what it did comes as one.
            let rows = q(&conn, "CREATE INDEX person_name FOR (n:Person) ON (n.name)", json!({}));
            assert_eq!(rows.len(), 1);
            assert!(rows[0]["result"].as_str().unwrap().contains("person_name"), "{:?}", rows);
            assert_eq!(exec(&conn, "CREATE INDEX person_name IF NOT EXISTS FOR (n:Person) ON (n.name)", json!({})), 0);
            let indexes = q(&conn, "SHOW INDEXES", json!({}));
            assert_eq!(indexes.len(), 1);
            assert_eq!(indexes[0]["name"], "person_name");
            assert_eq!(indexes[0]["label"], "Person");
            assert_eq!(indexes[0]["property"], "name");

            q(&conn, "CREATE CONSTRAINT city_name FOR (c:City) REQUIRE c.name IS UNIQUE", json!({}));
            let constraints = q(&conn, "SHOW CONSTRAINTS", json!({}));
            assert_eq!(constraints.len(), 1);
            assert_eq!(constraints[0]["name"], "city_name");
            let e = fail(&conn, "CREATE (:City {name: 'Recife'})", json!({}));
            assert_eq!(e.details.as_deref(), Some("GRAFEO-V001"));
            assert_eq!(count(&conn, "City"), 1);
            q(&conn, "DROP CONSTRAINT city_name", json!({}));
            q(&conn, "DROP INDEX person_name", json!({}));

            // There is no schema to read: the graph says what it holds.
            let labels: Vec<JsonValue> = q(&conn, "CALL db.labels()", json!({}))
                .into_iter()
                .map(|mut row| row.remove("label").unwrap())
                .collect();
            assert_eq!(labels, ["Admin", "City", "Person"]);
            let types: Vec<JsonValue> = q(&conn, "CALL db.relationshipTypes()", json!({}))
                .into_iter()
                .map(|mut row| row.remove("relationshipType").unwrap())
                .collect();
            assert_eq!(types, ["FOLLOWS", "LIVES_IN"]);
            let keys: Vec<JsonValue> = q(&conn, "CALL db.propertyKeys()", json!({}))
                .into_iter()
                .map(|mut row| row.remove("propertyKey").unwrap())
                .collect();
            assert_eq!(keys, ["age", "name", "since"]);

            let plan = one(&conn, "EXPLAIN MATCH (n:Person) RETURN n", json!({}));
            assert!(plan["plan"].as_str().unwrap().contains("Person"), "{}", plan);
            close(&conn);
        });
    }

    #[test]
    fn merge_and_updates() {
        engine(|| {
            let conn = open(&memory());
            let merge = "MERGE (p:Person {name: $name}) ON CREATE SET p.seen = 1 ON MATCH SET p.seen = p.seen + 1 RETURN p.seen AS seen";
            assert_eq!(one(&conn, merge, json!({"name": "Ana"}))["seen"], 1);
            assert_eq!(one(&conn, merge, json!({"name": "Ana"}))["seen"], 2);
            assert_eq!(count(&conn, "Person"), 1);

            // A list of maps in one statement.
            assert_eq!(
                exec(
                    &conn,
                    "UNWIND $rows AS row CREATE (:Person {name: row.name, age: row.age})",
                    json!({"rows": [{"name": "Bia", "age": 25}, {"name": "Caio", "age": 41}]})
                ),
                8
            );
            let rows = q(
                &conn,
                "MATCH (p:Person) WHERE p.age > $min RETURN p.name AS name ORDER BY name",
                json!({"min": 20}),
            );
            assert_eq!(rows.len(), 2);
            // A property that is not there reads as null.
            assert_eq!(
                one(&conn, "MATCH (p:Person {name: 'Ana'}) RETURN p.age AS age", json!({}))["age"],
                json!(null)
            );
            // Setting null removes it.
            exec(&conn, "MATCH (p:Person {name: 'Bia'}) SET p.age = null", json!({}));
            assert_eq!(
                one(&conn, "MATCH (p:Person {name: 'Bia'}) RETURN keys(p) AS k", json!({}))["k"],
                json!(["name"])
            );
            close(&conn);
        });
    }

    #[test]
    fn limits_are_options_of_the_open() {
        engine(|| {
            // A statement that runs past the time limit is cancelled; the
            // connection goes on.
            let conn = open(&json!({"query_timeout_ms": 40}).to_string());
            let e = fail(
                &conn,
                "UNWIND range(1, 5000) AS a UNWIND range(1, 5000) AS b RETURN count(*) AS c",
                json!({}),
            );
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(e.details.as_deref(), Some("GRAFEO-Q003"));
            assert_eq!(one(&conn, "RETURN 1 AS x", json!({}))["x"], 1);
            close(&conn);

            // 0 lifts the limit.
            let conn = open(&json!({"query_timeout_ms": 0}).to_string());
            assert_eq!(
                one(&conn, "UNWIND range(1, 300) AS a UNWIND range(1, 300) AS b RETURN count(*) AS c", json!({}))["c"],
                90000
            );
            close(&conn);

            // A write that would pass the memory limit is refused whole.
            let conn = open(&json!({"memory_limit": 4 * 1024 * 1024}).to_string());
            let e = fail(
                &conn,
                "UNWIND range(1, 200000) AS i CREATE (:Big {i: i, s: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'})",
                json!({}),
            );
            assert_eq!(e.details.as_deref(), Some("GRAFEO-S001"));
            assert_eq!(count(&conn, "Big"), 0);
            close(&conn);

            let scratch = Scratch::new("sync");
            let cfg = json!({"path": scratch.db().to_str().unwrap(), "sync_on_commit": true}).to_string();
            let conn = open(&cfg);
            exec(&conn, "CREATE (:Durable)", json!({}));
            close(&conn);
            let conn = open(&cfg);
            assert_eq!(count(&conn, "Durable"), 1);
            close(&conn);
        });
    }

    // ─── Two processes on one file ───

    /// Not a test of its own: the tests below run this binary again with
    /// `ANAKI_GRAFEO_HOLD` set, and this then holds a database open until
    /// its stdin closes (`rw`, `ro`) or writes to it and waits to be killed
    /// (`crash`).
    #[test]
    fn holder_process() {
        let Ok(spec) = std::env::var("ANAKI_GRAFEO_HOLD") else {
            return;
        };
        let (mode, path) = spec.split_once('|').unwrap();
        let config: GrafeoConfig =
            serde_json::from_str(&config(Path::new(path), mode == "ro")).unwrap();
        match State::open(&config) {
            Ok(mut state) => {
                if mode == "crash" {
                    // Commits in quick succession, then work left open.
                    for n in 0..200 {
                        state
                            .run("CREATE (:Survivor {n: $n})", &json!({"n": n}).to_string())
                            .unwrap();
                    }
                    state.run("BEGIN; CREATE (:Survivor {n: -1})", "").unwrap();
                }
                println!("READY");
                std::io::stdout().flush().unwrap();
                let mut line = String::new();
                let _ = std::io::stdin().read_line(&mut line);
                state.close().unwrap();
            }
            Err(e) => {
                println!("FAILED {}", e.message);
                std::io::stdout().flush().unwrap();
            }
        }
    }

    fn hold(mode: &str, path: &Path) -> std::process::Child {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "grafeo::tests::holder_process", "--nocapture"])
            .env("ANAKI_GRAFEO_HOLD", format!("{}|{}", mode, path.display()))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        loop {
            let line = lines.next().expect("the holder exited early").unwrap();
            if line.starts_with("READY") {
                return child;
            }
            assert!(!line.starts_with("FAILED"), "{}", line);
        }
    }

    fn release(mut child: std::process::Child) {
        drop(child.stdin.take());
        child.wait().unwrap();
    }

    #[test]
    fn two_processes_on_one_file() {
        if std::env::var("ANAKI_GRAFEO_HOLD").is_ok() {
            return;
        }
        engine(|| {
            let scratch = Scratch::new("processes");
            let conn = open(&config(&scratch.db(), false));
            social(&conn);
            close(&conn);

            let locked = |read_only: bool| {
                let e = open_err(&config(&scratch.db(), read_only));
                assert_eq!(e.code, "CONNECTION_ERROR");
                assert_eq!(e.details.as_deref(), Some("GRAFEO-S004"), "{}", e.message);
                assert!(e.message.contains("another process"), "{}", e.message);
            };

            // A writer has the file to itself.
            let writer = hold("rw", &scratch.db());
            locked(false);
            locked(true);
            release(writer);

            // Readers share it, and keep writers out.
            let reader = hold("ro", &scratch.db());
            let conn = open(&config(&scratch.db(), true));
            assert_eq!(count(&conn, "Person"), 3);
            close(&conn);
            locked(false);
            release(reader);

            // Once they are gone the file opens for writing again.
            let conn = open(&config(&scratch.db(), false));
            exec(&conn, "CREATE (:Person {name: 'Dani'})", json!({}));
            close(&conn);
        });
    }

    #[test]
    fn a_process_that_dies_loses_only_what_was_not_committed() {
        if std::env::var("ANAKI_GRAFEO_HOLD").is_ok() {
            return;
        }
        engine(|| {
            let scratch = Scratch::new("crash");
            let mut writer = hold("crash", &scratch.db());
            writer.kill().unwrap();
            writer.wait().unwrap();

            // The lock died with the process; the log is replayed. Every
            // commit is there, the last ones included, and the open
            // transaction is not.
            let conn = open(&config(&scratch.db(), false));
            let row = one(
                &conn,
                "MATCH (s:Survivor) RETURN count(s) AS c, min(s.n) AS low, max(s.n) AS high",
                json!({}),
            );
            assert_eq!(row, json!({"c": 200, "low": 0, "high": 199}));
            close(&conn);
            assert_eq!(scratch.files(), ["graph.grafeo"]);
        });
    }
}
