//! LadybugDB connector: an embedded property graph database queried with
//! Cypher (the community continuation of Kuzu).
//!
//! The database is a file on disk (or lives in memory), so there is no
//! network, no pool and no authentication: `open` takes a path.
//!
//! Wire format, shared with the Neo4j connector so one decoder serves both:
//!
//! - `sql` carries the Cypher text. Without parameters it may hold several
//!   statements separated by `;`: they run in order, the first one that fails
//!   stops the script and is the error reported, and the rows returned are
//!   those of the last one.
//! - `params_json` is a JSON **object** of named parameters (`$name`).
//! - Values JSON cannot express travel as tagged objects:
//!   `{"$type": "node" | "relationship" | "path" | "date" | "dateTime" |
//!   "duration" | "bytes" | "float" | "internalId" | "bigInt", ...}`.
//!
//! Build note: the `lbug` crate links a prebuilt static engine that needs
//! OpenSSL 3 at link time. `openssl-sys` (vendored) supplies a static one so
//! the resulting dylib carries no runtime dependency on a system OpenSSL.
//! On a Mac with Homebrew's OpenSSL installed, set `OPENSSL_DIR` to an empty
//! directory for release builds (scripts/build_native.sh does), or the
//! Homebrew dylib is picked up instead. Dynamically loaded engine extensions
//! (`INSTALL`/`LOAD EXTENSION`) are not supported: the dylib does not export
//! the engine symbols they resolve against.

use crate::connector::DatabaseConnector;
use crate::cypher_script::{skip_block_comment, skip_line_comment, split_statements};
use crate::error::AnakiError;
use base64::Engine as _;
use chrono::{DateTime, NaiveDate, NaiveDateTime, SecondsFormat, Utc};
use lbug::{Connection, Database, InternalID, LogicalType, NodeVal, RelVal, SystemConfig, Value};
use serde::Deserialize;
use serde_json::{Map as JsonMap, Value as JsonValue};
use std::sync::{Arc, Mutex, MutexGuard};

// Forces the vendored static OpenSSL into the link: the engine's extension
// installer references it, and nothing in this crate calls it directly.
use openssl_sys as _;

/// An open database and the single connection every call goes through.
///
/// Field order matters: `conn` borrows the database and must be dropped
/// before it.
struct Session {
    conn: Connection<'static>,
    txn: Txn,
    _db: Box<Database>,
}

/// Where the session stands with respect to an explicit transaction.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Txn {
    /// None open: every statement commits on its own.
    None,
    Open,
    /// A statement failed inside the transaction, which rolled it back. The
    /// caller has not ended it yet, and nothing may run until it does.
    Aborted,
}

const ABORTED: &str = "The transaction was rolled back because a statement in it failed. \
     Nothing else can run in it: roll it back to continue.";

type Shared = Arc<Mutex<Option<Session>>>;

/// The session currently open in this process, if any.
///
/// The FFI layer builds the new connector before it drops the old one, which
/// for a file database would mean two engines on the same file at once.
/// `open` closes whatever is registered here first.
static ACTIVE: Mutex<Option<Shared>> = Mutex::new(None);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub struct LadybugConnector {
    session: Shared,
}

#[derive(Debug, Deserialize)]
struct LadybugConfig {
    /// Database file. Empty or `:memory:` opens an in-memory database.
    #[serde(default)]
    path: String,
    #[serde(default)]
    read_only: bool,
    /// Bytes. Unset keeps the engine default, a large share of the machine's
    /// memory.
    buffer_pool_size: Option<u64>,
    max_num_threads: Option<u64>,
    /// Bytes of address space reserved for the database.
    max_db_size: Option<u64>,
    enable_compression: Option<bool>,
    auto_checkpoint: Option<bool>,
    checkpoint_threshold: Option<i64>,
    /// Milliseconds a statement may run; unset or 0 means no limit.
    query_timeout_ms: Option<u64>,
}

fn is_memory_path(path: &str) -> bool {
    let path = path.trim();
    path.is_empty() || path == ":memory:"
}

// ─── Errors ───

/// The binding wraps what the engine says (`Query execution failed: Binder
/// exception: Table X does not exist.`). The wrapper adds nothing a caller
/// can act on, so it is dropped.
fn engine_message(e: &lbug::Error) -> String {
    let text = e.to_string();
    for wrapper in ["Query execution failed: ", "Query preparation failed: "] {
        if let Some(rest) = text.strip_prefix(wrapper) {
            return rest.to_string();
        }
    }
    text
}

/// The engine prefixes its messages with the kind of failure
/// (`Binder exception: ...`); that kind becomes the error details.
fn error_kind(message: &str) -> Option<String> {
    let (head, _) = message.split_once(':')?;
    let head = head.trim();
    let lower = head.to_ascii_lowercase();
    (lower.ends_with("exception") || lower.ends_with("error")).then(|| head.to_string())
}

fn map_err(e: lbug::Error) -> AnakiError {
    let message = engine_message(&e);
    let details = error_kind(&message);
    AnakiError::query(message, details)
}

fn txn_err(context: &str, e: lbug::Error) -> AnakiError {
    AnakiError::transaction(format!("{}: {}", context, engine_message(&e)))
}

fn bad_param(msg: impl Into<String>) -> AnakiError {
    AnakiError::query(format!("Invalid Ladybug parameter: {}", msg.into()), None)
}

fn bad_value(msg: impl Into<String>) -> AnakiError {
    AnakiError::query(
        format!("Failed to convert Ladybug value: {}", msg.into()),
        None,
    )
}

fn not_open() -> AnakiError {
    AnakiError::connection("Ladybug database is not open")
}

// ─── JSON -> Value (parameters) ───

fn json_to_value(v: JsonValue) -> Result<Value, AnakiError> {
    Ok(match v {
        JsonValue::Null => Value::Null(LogicalType::Any),
        JsonValue::Bool(b) => Value::Bool(b),
        JsonValue::Number(n) => {
            if let Some(i) = n.as_i64() {
                Value::Int64(i)
            } else if let Some(u) = n.as_u64() {
                Value::UInt64(u)
            } else {
                Value::Double(n.as_f64().ok_or_else(|| bad_param("number out of range"))?)
            }
        }
        JsonValue::String(s) => Value::String(s),
        JsonValue::Array(items) => list_to_value(items)?,
        JsonValue::Object(map) => match map.get("$type") {
            Some(JsonValue::String(tag)) => tagged_to_value(tag, &map)?,
            Some(_) => return Err(bad_param("\"$type\" must be a string")),
            None => Value::Struct(
                map.into_iter()
                    .map(|(k, v)| Ok((k, json_to_value(v)?)))
                    .collect::<Result<_, AnakiError>>()?,
            ),
        },
    })
}

/// A Ladybug list holds one element type. JSON numbers are the one place a
/// caller cannot control that (`[1, 2.5]`), so whole numbers are widened to
/// doubles when the list mixes the two.
fn list_to_value(items: Vec<JsonValue>) -> Result<Value, AnakiError> {
    let mut values = items
        .into_iter()
        .map(json_to_value)
        .collect::<Result<Vec<_>, _>>()?;

    let has_double = values.iter().any(|v| matches!(v, Value::Double(_)));
    if has_double {
        for v in &mut values {
            match v {
                Value::Int64(i) => *v = Value::Double(*i as f64),
                Value::UInt64(u) => *v = Value::Double(*u as f64),
                _ => {}
            }
        }
    }

    let child = values
        .iter()
        .find(|v| !matches!(v, Value::Null(_)))
        .map(LogicalType::from)
        .unwrap_or(LogicalType::Any);
    for v in &mut values {
        if matches!(v, Value::Null(_)) {
            *v = Value::Null(child.clone());
        }
    }
    Ok(Value::List(child, values))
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

fn field_i64(map: &JsonMap<String, JsonValue>, tag: &str, key: &str) -> Result<i64, AnakiError> {
    match map.get(key) {
        None | Some(JsonValue::Null) => Ok(0),
        Some(v) => v
            .as_i64()
            .ok_or_else(|| bad_param(format!("{} needs an integer \"{}\"", tag, key))),
    }
}

fn timestamp_from_utc(dt: DateTime<Utc>) -> Result<time::OffsetDateTime, AnakiError> {
    let nanos = i128::from(dt.timestamp()) * 1_000_000_000 + i128::from(dt.timestamp_subsec_nanos());
    time::OffsetDateTime::from_unix_timestamp_nanos(nanos)
        .map_err(|e| bad_param(format!("timestamp out of range: {}", e)))
}

pub(crate) fn parse_internal_id(s: &str) -> Result<InternalID, AnakiError> {
    let parsed = s.split_once(':').and_then(|(table, offset)| {
        Some(InternalID {
            table_id: table.trim().parse().ok()?,
            offset: offset.trim().parse().ok()?,
        })
    });
    parsed.ok_or_else(|| bad_param(format!("internal id \"{}\" is not \"table:offset\"", s)))
}

/// Converts a tagged parameter object (`{"$type": "...", ...}`).
fn tagged_to_value(tag: &str, map: &JsonMap<String, JsonValue>) -> Result<Value, AnakiError> {
    Ok(match tag {
        "date" => {
            let s = field_str(map, tag, "value")?;
            let date = NaiveDate::parse_from_str(s, "%Y-%m-%d")
                .map_err(|e| bad_param(format!("date \"{}\": {}", s, e)))?;
            let days = date
                .signed_duration_since(NaiveDate::from_ymd_opt(1970, 1, 1).unwrap())
                .num_days();
            let date = time::Date::from_ordinal_date(1970, 1)
                .unwrap()
                .checked_add(time::Duration::days(days))
                .ok_or_else(|| bad_param(format!("date \"{}\" is out of range", s)))?;
            Value::Date(date)
        }
        // Ladybug's TIMESTAMP is an instant without a zone, stored in UTC.
        "dateTime" => {
            let s = field_str(map, tag, "value")?;
            let dt = DateTime::parse_from_rfc3339(s)
                .map_err(|e| bad_param(format!("date-time \"{}\": {}", s, e)))?;
            Value::Timestamp(timestamp_from_utc(dt.with_timezone(&Utc))?)
        }
        // A wall clock is stored as is, as if it were UTC.
        "localDateTime" => {
            let s = field_str(map, tag, "value")?;
            let naive = NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f")
                .map_err(|e| bad_param(format!("local date-time \"{}\": {}", s, e)))?;
            Value::Timestamp(timestamp_from_utc(naive.and_utc())?)
        }
        "duration" => {
            if field_i64(map, tag, "months")? != 0 {
                return Err(bad_param(
                    "a duration with months cannot be sent as a parameter; \
                     build it in Cypher instead, e.g. interval('1 month')",
                ));
            }
            let total = time::Duration::days(field_i64(map, tag, "days")?)
                .checked_add(time::Duration::seconds(field_i64(map, tag, "seconds")?))
                .and_then(|d| {
                    d.checked_add(time::Duration::nanoseconds(
                        field_i64(map, tag, "nanoseconds").ok()?,
                    ))
                })
                .ok_or_else(|| bad_param("duration is out of range"))?;
            Value::Interval(total)
        }
        "bytes" => {
            let s = field_str(map, tag, "base64")?;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(s)
                .map_err(|e| bad_param(format!("bytes: {}", e)))?;
            Value::Blob(bytes)
        }
        "float" => match field_str(map, tag, "value")? {
            "NaN" => Value::Double(f64::NAN),
            "Infinity" => Value::Double(f64::INFINITY),
            "-Infinity" => Value::Double(f64::NEG_INFINITY),
            other => return Err(bad_param(format!("float \"{}\"", other))),
        },
        "internalId" => Value::InternalID(parse_internal_id(field_str(map, tag, "value")?)?),
        "bigInt" => {
            let s = field_str(map, tag, "value")?;
            let n: i128 = s
                .trim()
                .parse()
                .map_err(|_| bad_param(format!("bigInt \"{}\" does not fit in 128 bits", s)))?;
            Value::Int128(n)
        }
        "time" | "localTime" => {
            return Err(bad_param("Ladybug has no time-of-day type"));
        }
        "point" => return Err(bad_param("Ladybug has no point type")),
        "node" | "relationship" | "path" => {
            return Err(bad_param(format!(
                "a {} cannot be sent as a parameter; pass its key or properties instead",
                tag
            )))
        }
        other => return Err(bad_param(format!("unknown \"$type\": \"{}\"", other))),
    })
}

/// Parses the parameters of one statement. An empty string, `null`, `{}` and
/// `[]` all mean "no parameters"; a non-empty array is rejected because
/// Cypher parameters are named.
fn parse_params(params_json: &str) -> Result<Vec<(String, Value)>, AnakiError> {
    let trimmed = params_json.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let value: JsonValue = serde_json::from_str(trimmed)
        .map_err(|e| AnakiError::query("Failed to parse parameters", Some(e.to_string())))?;
    params_from_value(value)
}

fn params_from_value(value: JsonValue) -> Result<Vec<(String, Value)>, AnakiError> {
    match value {
        JsonValue::Null => Ok(Vec::new()),
        JsonValue::Array(items) if items.is_empty() => Ok(Vec::new()),
        JsonValue::Object(map) => map
            .into_iter()
            .map(|(k, v)| Ok((k, json_to_value(v)?)))
            .collect(),
        _ => Err(AnakiError::query(
            "Ladybug parameters must be a JSON object of named parameters, e.g. {\"id\": 1} for $id",
            None,
        )),
    }
}

// ─── Value -> JSON (results) ───

fn tagged(tag: &str) -> JsonMap<String, JsonValue> {
    let mut map = JsonMap::new();
    map.insert("$type".to_string(), JsonValue::String(tag.to_string()));
    map
}

fn with_value(tag: &str, value: String) -> JsonValue {
    let mut map = tagged(tag);
    map.insert("value".to_string(), JsonValue::String(value));
    JsonValue::Object(map)
}

fn float_to_json(f: f64) -> JsonValue {
    match serde_json::Number::from_f64(f) {
        Some(n) => JsonValue::Number(n),
        // JSON has no NaN/Infinity.
        None => with_value(
            "float",
            if f.is_nan() {
                "NaN"
            } else if f > 0.0 {
                "Infinity"
            } else {
                "-Infinity"
            }
            .to_string(),
        ),
    }
}

/// Integers past 64 signed bits do not survive JSON readers that keep
/// numbers as doubles or 64-bit ints, so they travel as text.
fn wide_int_to_json(n: i128) -> JsonValue {
    match i64::try_from(n) {
        Ok(i) => JsonValue::from(i),
        Err(_) => with_value("bigInt", n.to_string()),
    }
}

fn timestamp_to_json(dt: time::OffsetDateTime) -> Result<JsonValue, AnakiError> {
    let nanos = dt.unix_timestamp_nanos();
    let secs = i64::try_from(nanos.div_euclid(1_000_000_000))
        .map_err(|_| bad_value("timestamp out of range"))?;
    let sub = nanos.rem_euclid(1_000_000_000) as u32;
    let utc = DateTime::<Utc>::from_timestamp(secs, sub)
        .ok_or_else(|| bad_value("timestamp out of range"))?;
    Ok(with_value(
        "dateTime",
        utc.to_rfc3339_opts(SecondsFormat::AutoSi, false),
    ))
}

fn duration_to_json(d: time::Duration) -> JsonValue {
    let days = d.whole_days();
    let rest = d - time::Duration::days(days);
    let mut seconds = rest.whole_seconds();
    let mut nanos = i64::from(rest.subsec_nanoseconds());
    // Same shape as the Neo4j connector: the nanosecond part is never
    // negative.
    if nanos < 0 {
        seconds -= 1;
        nanos += 1_000_000_000;
    }
    let mut map = tagged("duration");
    map.insert("months".to_string(), JsonValue::from(0));
    map.insert("days".to_string(), JsonValue::from(days));
    map.insert("seconds".to_string(), JsonValue::from(seconds));
    map.insert("nanoseconds".to_string(), JsonValue::from(nanos));
    JsonValue::Object(map)
}

fn properties_to_json(
    properties: &[(String, Value)],
) -> Result<JsonMap<String, JsonValue>, AnakiError> {
    let mut out = JsonMap::with_capacity(properties.len());
    for (name, value) in properties {
        out.insert(name.clone(), value_to_json(value.clone())?);
    }
    Ok(out)
}

fn node_to_json(node: &NodeVal) -> Result<JsonValue, AnakiError> {
    let mut map = tagged("node");
    map.insert(
        "id".to_string(),
        JsonValue::String(node.get_node_id().to_string()),
    );
    map.insert(
        "labels".to_string(),
        JsonValue::Array(vec![JsonValue::String(node.get_label_name().clone())]),
    );
    map.insert(
        "properties".to_string(),
        JsonValue::Object(properties_to_json(node.get_properties())?),
    );
    Ok(JsonValue::Object(map))
}

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in bytes {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

/// The engine's relationship id is not reachable through its Rust binding,
/// so a relationship is keyed by what identifies it in a result: endpoints,
/// type and, when it has any, a digest of its properties. The same
/// relationship gets the same key in every row and every query; two parallel
/// relationships of one type with identical properties share a key.
///
/// Null properties are left out of the digest: a pattern that spans several
/// relationship tables pads each relationship with the other tables'
/// properties as nulls, and the key must not depend on the pattern.
fn relationship_key(
    start: &str,
    end: &str,
    typ: &str,
    properties: &JsonMap<String, JsonValue>,
) -> String {
    let set: JsonMap<String, JsonValue> = properties
        .iter()
        .filter(|(_, v)| !v.is_null())
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    let mut key = format!("{}>{}:{}", start, end, typ);
    if !set.is_empty() {
        let text = serde_json::to_string(&set).unwrap_or_default();
        key.push_str(&format!("#{:016x}", fnv1a64(text.as_bytes())));
    }
    key
}

fn relationship_to_json(rel: &RelVal) -> Result<JsonValue, AnakiError> {
    let start = rel.get_src_node().to_string();
    let end = rel.get_dst_node().to_string();
    let typ = rel.get_label_name().clone();
    let properties = properties_to_json(rel.get_properties())?;

    let mut map = tagged("relationship");
    map.insert(
        "id".to_string(),
        JsonValue::String(relationship_key(&start, &end, &typ, &properties)),
    );
    map.insert("startNodeId".to_string(), JsonValue::String(start));
    map.insert("endNodeId".to_string(), JsonValue::String(end));
    map.insert("type".to_string(), JsonValue::String(typ));
    map.insert("properties".to_string(), JsonValue::Object(properties));
    Ok(JsonValue::Object(map))
}

/// A map key that is not a string is rendered the way the engine prints it.
fn map_key(key: Value) -> String {
    match key {
        Value::String(s) => s,
        other => other.to_string(),
    }
}

fn value_to_json(v: Value) -> Result<JsonValue, AnakiError> {
    Ok(match v {
        Value::Null(_) => JsonValue::Null,
        Value::Bool(b) => JsonValue::Bool(b),
        Value::Int64(i) => JsonValue::from(i),
        Value::Int32(i) => JsonValue::from(i),
        Value::Int16(i) => JsonValue::from(i),
        Value::Int8(i) => JsonValue::from(i),
        Value::UInt64(u) => wide_int_to_json(i128::from(u)),
        Value::UInt32(u) => JsonValue::from(u),
        Value::UInt16(u) => JsonValue::from(u),
        Value::UInt8(u) => JsonValue::from(u),
        Value::Int128(i) => wide_int_to_json(i),
        Value::Double(f) => float_to_json(f),
        Value::Float(f) => float_to_json(f64::from(f)),
        Value::Date(d) => with_value(
            "date",
            format!("{:04}-{:02}-{:02}", d.year(), u8::from(d.month()), d.day()),
        ),
        Value::Interval(d) => duration_to_json(d),
        Value::Timestamp(dt)
        | Value::TimestampTz(dt)
        | Value::TimestampNs(dt)
        | Value::TimestampMs(dt)
        | Value::TimestampSec(dt) => timestamp_to_json(dt)?,
        Value::InternalID(id) => with_value("internalId", id.to_string()),
        Value::String(s) => JsonValue::String(s),
        Value::Json(json) => json,
        Value::Blob(bytes) => {
            let mut map = tagged("bytes");
            map.insert(
                "base64".to_string(),
                JsonValue::String(base64::engine::general_purpose::STANDARD.encode(&bytes)),
            );
            JsonValue::Object(map)
        }
        Value::List(_, items) | Value::Array(_, items) => JsonValue::Array(
            items
                .into_iter()
                .map(value_to_json)
                .collect::<Result<_, _>>()?,
        ),
        Value::Struct(fields) => {
            let mut out = JsonMap::with_capacity(fields.len());
            for (name, value) in fields {
                out.insert(name, value_to_json(value)?);
            }
            JsonValue::Object(out)
        }
        Value::Node(node) => node_to_json(&node)?,
        Value::Rel(rel) => relationship_to_json(&rel)?,
        Value::RecursiveRel { nodes, rels } => {
            let mut map = tagged("path");
            map.insert(
                "nodes".to_string(),
                JsonValue::Array(nodes.iter().map(node_to_json).collect::<Result<_, _>>()?),
            );
            map.insert(
                "relationships".to_string(),
                JsonValue::Array(
                    rels.iter()
                        .map(relationship_to_json)
                        .collect::<Result<_, _>>()?,
                ),
            );
            JsonValue::Object(map)
        }
        Value::Map(_, entries) => {
            let mut out = JsonMap::with_capacity(entries.len());
            for (key, value) in entries {
                out.insert(map_key(key), value_to_json(value)?);
            }
            JsonValue::Object(out)
        }
        Value::Union { value, .. } => value_to_json(*value)?,
        Value::UUID(uuid) => JsonValue::String(uuid.to_string()),
        // Text keeps every digit; a JSON number would round to a double.
        Value::Decimal(d) => JsonValue::String(d.to_string()),
    })
}

// ─── Statements ───

/// What a statement does to the transaction, told by its first keyword.
#[derive(Debug, PartialEq, Eq)]
enum Control {
    Begin,
    Commit,
    Rollback,
    Other,
}

fn control_of(statement: &str) -> Control {
    let bytes = statement.as_bytes();
    let mut i = 0;
    loop {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if bytes[i..].starts_with(b"//") {
            i = skip_line_comment(bytes, i);
        } else if bytes[i..].starts_with(b"/*") {
            i = skip_block_comment(bytes, i);
        } else {
            break;
        }
    }
    let word: String = bytes[i..]
        .iter()
        .take_while(|b| b.is_ascii_alphabetic() || **b == b'_')
        .map(|b| b.to_ascii_uppercase() as char)
        .collect();
    match word.as_str() {
        "BEGIN" => Control::Begin,
        "COMMIT" | "COMMIT_SKIP_CHECKPOINT" => Control::Commit,
        "ROLLBACK" | "ROLLBACK_SKIP_CHECKPOINT" => Control::Rollback,
        _ => Control::Other,
    }
}

type Rows = Vec<JsonMap<String, JsonValue>>;

fn collect_rows(result: lbug::QueryResult<'_>) -> Result<Rows, AnakiError> {
    let names = result.get_column_names();
    let mut rows = Vec::new();
    for row in result {
        let row = row.map_err(|e| bad_value(e.to_string()))?;
        let mut map = JsonMap::with_capacity(names.len());
        for (name, value) in names.iter().zip(row) {
            map.insert(name.clone(), value_to_json(value)?);
        }
        rows.push(map);
    }
    Ok(rows)
}

impl Session {
    fn open(config: &LadybugConfig) -> Result<Self, AnakiError> {
        let mut system = SystemConfig::default().read_only(config.read_only);
        if let Some(v) = config.buffer_pool_size {
            system = system.buffer_pool_size(v);
        }
        if let Some(v) = config.max_num_threads {
            system = system.max_num_threads(v);
        }
        if let Some(v) = config.max_db_size {
            system = system.max_db_size(v);
        }
        if let Some(v) = config.enable_compression {
            system = system.enable_compression(v);
        }
        if let Some(v) = config.auto_checkpoint {
            system = system.auto_checkpoint(v);
        }
        if let Some(v) = config.checkpoint_threshold {
            system = system.checkpoint_threshold(v);
        }

        let in_memory = is_memory_path(&config.path);
        if in_memory && config.read_only {
            return Err(AnakiError::connection(
                "An in-memory Ladybug database cannot be opened read-only",
            ));
        }
        let opened = if in_memory {
            Database::in_memory(system)
        } else {
            Database::new(config.path.trim(), system)
        };
        let db = Box::new(opened.map_err(|e| {
            AnakiError::connection(format!(
                "Failed to open Ladybug database at \"{}\": {}",
                if in_memory { ":memory:" } else { config.path.trim() },
                e
            ))
        })?);

        // SAFETY: the database lives on the heap and is owned by the same
        // `Session` as the connection, which is declared before it and is
        // therefore dropped first. Nothing hands the reference out.
        let db_ref: &'static Database = unsafe { &*(db.as_ref() as *const Database) };
        let conn = Connection::new(db_ref)
            .map_err(|e| AnakiError::connection(format!("Failed to connect to Ladybug: {}", e)))?;
        if let Some(ms) = config.query_timeout_ms {
            conn.set_query_timeout(ms);
        }
        Ok(Session {
            conn,
            txn: Txn::None,
            _db: db,
        })
    }

    /// Runs `cypher`: one statement with its parameters, or, without
    /// parameters, a script of several.
    fn run(&mut self, cypher: &str, params_json: &str) -> Result<Rows, AnakiError> {
        let params = match parse_params(params_json) {
            Ok(params) => params,
            Err(e) => {
                self.fail();
                return Err(e);
            }
        };
        if !params.is_empty() {
            return self.prepared(cypher, &params);
        }
        let statements = split_statements(cypher);
        match statements.as_slice() {
            // Nothing but blanks or comments: the engine says so itself.
            [] => self.statement(cypher),
            [only] => self.statement(only),
            script => {
                let mut rows = Rows::new();
                for statement in script {
                    rows = self.statement(statement)?;
                }
                Ok(rows)
            }
        }
    }

    /// One statement without parameters.
    fn statement(&mut self, text: &str) -> Result<Rows, AnakiError> {
        match control_of(text) {
            // Transaction control typed as Cypher goes the same way as the
            // dedicated calls, so the session always knows where it stands.
            Control::Begin => self.begin(text).map(|_| Rows::new()),
            Control::Commit => self.end(text, true).map(|_| Rows::new()),
            Control::Rollback => self.end(text, false).map(|_| Rows::new()),
            Control::Other => {
                self.usable()?;
                let result = self.conn.query(text).map_err(map_err).and_then(collect_rows);
                if result.is_err() {
                    self.fail();
                }
                result
            }
        }
    }

    /// One statement with parameters.
    fn prepared(&mut self, cypher: &str, params: &[(String, Value)]) -> Result<Rows, AnakiError> {
        self.usable()?;
        let result = self.conn.prepare(cypher).map_err(map_err).and_then(|mut statement| {
            let params = params.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
            self.conn
                .execute(&mut statement, params)
                .map_err(map_err)
                .and_then(collect_rows)
        });
        if result.is_err() {
            self.fail();
        }
        result
    }

    fn usable(&self) -> Result<(), AnakiError> {
        match self.txn {
            Txn::Aborted => Err(AnakiError::transaction(ABORTED)),
            _ => Ok(()),
        }
    }

    /// Records that a statement failed. Inside a transaction, that ends it.
    ///
    /// The engine rolls a transaction back on its own when a statement in it
    /// fails at bind or run time, and from then on runs whatever comes next
    /// in auto-commit mode. Left at that, the rest of what the caller still
    /// believes to be one transaction would be committed piece by piece. So
    /// the session remembers the failure and refuses statements until the
    /// caller ends the transaction. The `ROLLBACK` covers the failures the
    /// engine does not roll back for (a syntax error, a parameter refused
    /// here) so that every failure has the same outcome; when the engine has
    /// already rolled back it is refused, which is fine.
    fn fail(&mut self) {
        if self.txn == Txn::Open {
            let _ = self.conn.query("ROLLBACK");
            self.txn = Txn::Aborted;
        }
    }

    fn begin(&mut self, statement: &str) -> Result<(), AnakiError> {
        match self.txn {
            Txn::None => {}
            Txn::Open => {
                return Err(AnakiError::transaction(
                    "A transaction is already open; Ladybug transactions do not nest",
                ))
            }
            Txn::Aborted => return Err(AnakiError::transaction(ABORTED)),
        }
        self.conn
            .query(statement)
            .map_err(|e| txn_err("Failed to begin transaction", e))?;
        self.txn = Txn::Open;
        Ok(())
    }

    /// Ends the transaction with `statement`, a `COMMIT` or a `ROLLBACK`.
    fn end(&mut self, statement: &str, commit: bool) -> Result<(), AnakiError> {
        // Whatever the outcome, the transaction is over.
        match (std::mem::replace(&mut self.txn, Txn::None), commit) {
            (Txn::None, _) => Err(AnakiError::transaction("No transaction in progress")),
            // Already rolled back when the statement failed.
            (Txn::Aborted, false) => Ok(()),
            (Txn::Aborted, true) => Err(AnakiError::transaction(
                "The transaction was rolled back because a statement in it failed; \
                 nothing was committed",
            )),
            (Txn::Open, _) => self.conn.query(statement).map(|_| ()).map_err(|e| {
                txn_err(if commit { "Failed to commit" } else { "Failed to roll back" }, e)
            }),
        }
    }
}

impl LadybugConnector {
    fn with_session<T>(
        &self,
        f: impl FnOnce(&mut Session) -> Result<T, AnakiError>,
    ) -> Result<T, AnakiError> {
        let mut guard = lock(&self.session);
        f(guard.as_mut().ok_or_else(not_open)?)
    }
}

/// Closes a session: an open transaction is rolled back, then the connection
/// and the database are dropped, which checkpoints and releases the file.
fn close_shared(shared: &Shared) {
    if let Some(mut session) = lock(shared).take() {
        if session.txn == Txn::Open {
            let _ = session.end("ROLLBACK", false);
        }
    }
}

#[async_trait::async_trait]
impl DatabaseConnector for LadybugConnector {
    async fn open(config_json: &str) -> Result<Self, AnakiError> {
        let config: LadybugConfig = serde_json::from_str(config_json)
            .map_err(|e| AnakiError::connection(format!("Invalid config: {}", e)))?;

        let mut active = lock(&ACTIVE);
        if let Some(previous) = active.take() {
            close_shared(&previous);
        }
        let shared: Shared = Arc::new(Mutex::new(Some(Session::open(&config)?)));
        *active = Some(shared.clone());
        Ok(LadybugConnector { session: shared })
    }

    async fn close(&self) -> Result<(), AnakiError> {
        close_shared(&self.session);
        let mut active = lock(&ACTIVE);
        if active
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, &self.session))
        {
            *active = None;
        }
        Ok(())
    }

    async fn query(&self, sql: &str, params_json: &str) -> Result<Rows, AnakiError> {
        self.with_session(|session| session.run(sql, params_json))
    }

    /// The engine reports no change counts, so this is always 0.
    async fn execute(&self, sql: &str, params_json: &str) -> Result<u64, AnakiError> {
        self.with_session(|session| session.run(sql, params_json))?;
        Ok(0)
    }

    /// Runs one statement once per parameter map, all or nothing. Returns
    /// how many times it ran.
    async fn execute_batch(&self, sql: &str, params_list_json: &str) -> Result<u64, AnakiError> {
        fn parse_sets(json: &str) -> Result<Vec<Vec<(String, Value)>>, AnakiError> {
            let list: Vec<JsonValue> = serde_json::from_str(json).map_err(|e| {
                AnakiError::query("Failed to parse batch parameters", Some(e.to_string()))
            })?;
            list.into_iter().map(params_from_value).collect()
        }

        fn run_all(session: &Session, sql: &str, sets: &[Vec<(String, Value)>]) -> Result<u64, AnakiError> {
            let mut statement = session.conn.prepare(sql).map_err(map_err)?;
            let mut count = 0u64;
            for set in sets {
                let params = set.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
                session
                    .conn
                    .execute(&mut statement, params)
                    .map_err(map_err)?;
                count += 1;
            }
            Ok(count)
        }

        self.with_session(|session| {
            session.usable()?;
            let sets = match parse_sets(params_list_json) {
                Ok(sets) => sets,
                Err(e) => {
                    session.fail();
                    return Err(e);
                }
            };
            if sets.is_empty() {
                return Ok(0);
            }

            let own_txn = session.txn == Txn::None;
            if own_txn {
                session.begin("BEGIN TRANSACTION")?;
            }
            match run_all(session, sql, &sets) {
                Ok(count) => {
                    if own_txn {
                        session.end("COMMIT", true)?;
                    }
                    Ok(count)
                }
                Err(e) => {
                    // Rolls back; a surrounding transaction stays aborted
                    // until its owner ends it.
                    session.fail();
                    if own_txn {
                        let _ = session.end("ROLLBACK", false);
                    }
                    Err(e)
                }
            }
        })
    }

    async fn begin_transaction(&self) -> Result<(), AnakiError> {
        self.with_session(|session| session.begin("BEGIN TRANSACTION"))
    }

    async fn commit(&self) -> Result<(), AnakiError> {
        self.with_session(|session| session.end("COMMIT", true))
    }

    async fn rollback(&self) -> Result<(), AnakiError> {
        self.with_session(|session| session.end("ROLLBACK", false))
    }

    async fn ping(&self) -> Result<bool, AnakiError> {
        // Straight to the engine: a ping neither needs nor disturbs the
        // transaction bookkeeping.
        self.with_session(|session| {
            session
                .conn
                .query("RETURN 1 AS ok")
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

    // ─── Codec, without the engine ───

    fn round_trip(v: JsonValue) -> JsonValue {
        value_to_json(json_to_value(v).unwrap()).unwrap()
    }

    #[test]
    fn plain_values_round_trip() {
        let v = json!({"a": 1, "b": [true, null, "x"], "c": 1.5, "d": {"e": "f"}});
        assert_eq!(round_trip(v.clone()), v);
    }

    #[test]
    fn tagged_values_round_trip() {
        for v in [
            json!({"$type": "date", "value": "2026-12-21"}),
            json!({"$type": "date", "value": "0980-02-28"}),
            json!({"$type": "dateTime", "value": "2026-12-21T10:00:00.123456+00:00"}),
            json!({"$type": "duration", "months": 0, "days": 3, "seconds": 7, "nanoseconds": 5000}),
            json!({"$type": "duration", "months": 0, "days": -1, "seconds": -2, "nanoseconds": 500000000}),
            json!({"$type": "bytes", "base64": "AAEC/w=="}),
            json!({"$type": "internalId", "value": "3:42"}),
            json!({"$type": "bigInt", "value": "-170141183460469231731687303715884105728"}),
        ] {
            assert_eq!(round_trip(v.clone()), v, "{}", v);
        }
    }

    #[test]
    fn date_times_are_stored_as_utc_instants() {
        assert_eq!(
            round_trip(json!({"$type": "dateTime", "value": "2026-12-21T12:00:00.5-03:00"})),
            json!({"$type": "dateTime", "value": "2026-12-21T15:00:00.500+00:00"})
        );
        // A wall clock is kept as written.
        assert_eq!(
            round_trip(json!({"$type": "localDateTime", "value": "2026-12-21T12:00:00"})),
            json!({"$type": "dateTime", "value": "2026-12-21T12:00:00+00:00"})
        );
    }

    #[test]
    fn nan_survives_as_tagged_float() {
        let v = json!({"$type": "float", "value": "NaN"});
        assert_eq!(round_trip(v.clone()), v);
        assert_eq!(float_to_json(f64::NEG_INFINITY)["value"], "-Infinity");
    }

    #[test]
    fn a_big_int_that_fits_comes_back_as_a_number() {
        assert_eq!(round_trip(json!({"$type": "bigInt", "value": "42"})), json!(42));
        assert_eq!(
            value_to_json(Value::UInt64(u64::MAX)).unwrap(),
            json!({"$type": "bigInt", "value": "18446744073709551615"})
        );
    }

    #[test]
    fn mixed_numeric_lists_widen_to_doubles() {
        match json_to_value(json!([1, 2.5, null])).unwrap() {
            Value::List(LogicalType::Double, items) => {
                assert_eq!(items[0], Value::Double(1.0));
                assert_eq!(items[2], Value::Null(LogicalType::Double));
            }
            other => panic!("{:?}", other),
        }
        assert!(matches!(
            json_to_value(json!([1, 2])).unwrap(),
            Value::List(LogicalType::Int64, _)
        ));
    }

    #[test]
    fn rejects_bad_parameters() {
        for (bad, hint) in [
            (json!({"$type": "node", "id": "0:1"}), "cannot be sent"),
            (json!({"$type": "nope"}), "unknown"),
            (json!({"$type": 3}), "must be a string"),
            (json!({"$type": "time", "value": "10:00:00"}), "no time-of-day"),
            (json!({"$type": "point", "srid": 7203, "x": 1, "y": 2}), "no point"),
            (json!({"$type": "duration", "months": 1}), "months"),
            (json!({"$type": "date", "value": "21/12/2026"}), "date"),
            (json!({"$type": "internalId", "value": "12"}), "table:offset"),
        ] {
            let e = json_to_value(bad.clone()).unwrap_err();
            assert!(e.message.contains(hint), "{} -> {}", bad, e.message);
        }
        assert!(params_from_value(json!([1, 2])).is_err());
        assert!(parse_params("not json").is_err());
    }

    #[test]
    fn empty_parameters_are_accepted() {
        for raw in ["", "  ", "null", "{}", "[]"] {
            assert!(parse_params(raw).unwrap().is_empty(), "{:?}", raw);
        }
    }

    #[test]
    fn relationship_keys_ignore_null_padding() {
        let with = |v: JsonValue| v.as_object().unwrap().clone();
        let bare = relationship_key("0:1", "0:2", "FOLLOWS", &JsonMap::new());
        assert_eq!(bare, "0:1>0:2:FOLLOWS");
        assert_eq!(
            relationship_key("0:1", "0:2", "FOLLOWS", &with(json!({"since": null}))),
            bare
        );
        let a = relationship_key("0:1", "0:2", "FOLLOWS", &with(json!({"since": 2020})));
        let padded =
            relationship_key("0:1", "0:2", "FOLLOWS", &with(json!({"since": 2020, "role": null})));
        let b = relationship_key("0:1", "0:2", "FOLLOWS", &with(json!({"since": 2021})));
        assert_eq!(a, padded);
        assert_ne!(a, b);
        assert!(a.starts_with("0:1>0:2:FOLLOWS#"), "{}", a);
    }

    #[test]
    fn error_kind_comes_from_the_engine_prefix() {
        assert_eq!(
            error_kind("Binder exception: Table X does not exist.").as_deref(),
            Some("Binder exception")
        );
        assert_eq!(error_kind("Interrupted."), None);
        assert_eq!(error_kind("note: something"), None);
    }

    #[test]
    fn transaction_control_is_told_by_the_first_keyword() {
        assert_eq!(control_of("BEGIN TRANSACTION"), Control::Begin);
        assert_eq!(control_of("  begin transaction read only"), Control::Begin);
        assert_eq!(control_of("// note\n/* more */ Commit"), Control::Commit);
        assert_eq!(control_of("COMMIT_SKIP_CHECKPOINT"), Control::Commit);
        assert_eq!(control_of("rollback"), Control::Rollback);
        assert_eq!(control_of("ROLLBACK_SKIP_CHECKPOINT;"), Control::Rollback);
        assert_eq!(control_of("MATCH (n) RETURN n"), Control::Other);
        assert_eq!(control_of("RETURN 'BEGIN'"), Control::Other);
        assert_eq!(control_of("COMMITTED"), Control::Other);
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
                "anaki-ladybug-{}-{}",
                name,
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Scratch(dir)
        }

        fn db(&self) -> PathBuf {
            self.0.join("graph.lbug")
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// 128 MiB of buffer pool: the engine default is a share of the machine's
    /// memory, far more than a test needs.
    const POOL: u64 = 128 * 1024 * 1024;

    fn config(path: &Path, read_only: bool) -> String {
        json!({"path": path.to_str().unwrap(), "read_only": read_only, "buffer_pool_size": POOL})
            .to_string()
    }

    fn memory() -> String {
        json!({"path": ":memory:", "buffer_pool_size": POOL}).to_string()
    }

    // Only one database can be open per process (see `ACTIVE`), so the
    // engine tests take turns.
    static TURN: Mutex<()> = Mutex::new(());

    fn engine<T>(body: impl FnOnce() -> T) -> T {
        let _turn = lock(&TURN);
        body()
    }

    fn open(config: &str) -> LadybugConnector {
        rt().block_on(LadybugConnector::open(config)).unwrap()
    }

    fn q(conn: &LadybugConnector, cypher: &str, params: JsonValue) -> Rows {
        rt().block_on(conn.query(cypher, &params.to_string()))
            .unwrap_or_else(|e| panic!("{}: {} ({:?})", cypher, e.message, e.details))
    }

    fn fail(conn: &LadybugConnector, cypher: &str, params: JsonValue) -> AnakiError {
        rt().block_on(conn.query(cypher, &params.to_string()))
            .expect_err(cypher)
    }

    fn one(conn: &LadybugConnector, cypher: &str, params: JsonValue) -> JsonValue {
        let mut rows = q(conn, cypher, params);
        assert_eq!(rows.len(), 1, "{}", cypher);
        JsonValue::Object(rows.remove(0))
    }

    fn close(conn: &LadybugConnector) {
        rt().block_on(conn.close()).unwrap();
    }

    fn social(conn: &LadybugConnector) {
        q(
            conn,
            "CREATE NODE TABLE Person(name STRING PRIMARY KEY, age INT64, born DATE, seen TIMESTAMP)",
            json!({}),
        );
        q(conn, "CREATE NODE TABLE City(name STRING PRIMARY KEY)", json!({}));
        q(conn, "CREATE REL TABLE FOLLOWS(FROM Person TO Person, since INT64)", json!({}));
        q(conn, "CREATE REL TABLE LIVES_IN(FROM Person TO City)", json!({}));
        for (name, age) in [("Ana", 30), ("Bia", 25), ("Caio", 41)] {
            q(
                conn,
                "CREATE (:Person {name: $name, age: $age})",
                json!({"name": name, "age": age}),
            );
        }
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
            close(&conn);
            assert!(scratch.db().is_file());
            // A clean close checkpoints: the write-ahead log is gone.
            assert!(!scratch.0.join("graph.lbug.wal").exists());
            assert!(rt().block_on(conn.ping()).is_err());

            let conn = open(&config(&scratch.db(), false));
            assert_eq!(one(&conn, "MATCH (p:Person) RETURN count(*) AS c", json!({}))["c"], 3);
            close(&conn);
        });
    }

    #[test]
    fn opens_in_memory() {
        engine(|| {
            for cfg in [memory(), json!({"buffer_pool_size": POOL}).to_string()] {
                let conn = open(&cfg);
                assert_eq!(one(&conn, "RETURN 1 + 1 AS two", json!({}))["two"], 2);
                close(&conn);
            }
            let e = rt()
                .block_on(LadybugConnector::open(
                    &json!({"path": ":memory:", "read_only": true}).to_string(),
                ))
                .err()
                .unwrap();
            assert_eq!(e.code, "CONNECTION_ERROR");
        });
    }

    #[test]
    fn columns_keep_the_order_of_the_return_clause() {
        engine(|| {
            let conn = open(&memory());
            let row = one(&conn, "RETURN 1 AS zebra, 2 AS apple, 3 AS mango", json!({}));
            let keys: Vec<&String> = row.as_object().unwrap().keys().collect();
            assert_eq!(keys, ["zebra", "apple", "mango"]);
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
            assert_eq!(a["labels"], json!(["Person"]));
            assert_eq!(a["properties"]["name"], "Ana");
            assert_eq!(a["properties"]["age"], 30);
            assert!(a["id"].as_str().unwrap().contains(':'), "{}", a["id"]);
            assert_eq!(r["$type"], "relationship");
            assert_eq!(r["type"], "FOLLOWS");
            assert_eq!(r["properties"], json!({"since": 2020}));
            // The ids are what ties a relationship to its nodes.
            assert_eq!(r["startNodeId"], a["id"]);
            assert_eq!(r["endNodeId"], b["id"]);
            assert!(r["id"].as_str().unwrap().starts_with(&format!(
                "{}>{}:FOLLOWS#",
                a["id"].as_str().unwrap(),
                b["id"].as_str().unwrap()
            )));

            // A node's id can be sent back to find it.
            let found = one(
                &conn,
                "MATCH (n) WHERE id(n) = $id RETURN n.name AS name",
                json!({"id": {"$type": "internalId", "value": b["id"]}}),
            );
            assert_eq!(found["name"], "Bia");
            let raw = one(&conn, "MATCH (n:Person {name: 'Bia'}) RETURN id(n) AS id", json!({}));
            assert_eq!(raw["id"], json!({"$type": "internalId", "value": b["id"]}));

            // A named path carries every node, ends included.
            let path = &one(
                &conn,
                "MATCH p = (:Person {name: 'Ana'})-[:FOLLOWS*1..3]->(:Person {name: 'Caio'}) RETURN p",
                json!({}),
            )["p"];
            assert_eq!(path["$type"], "path");
            let names: Vec<&str> = path["nodes"]
                .as_array()
                .unwrap()
                .iter()
                .map(|n| n["properties"]["name"].as_str().unwrap())
                .collect();
            assert_eq!(names, ["Ana", "Bia", "Caio"]);
            let rels = path["relationships"].as_array().unwrap();
            assert_eq!(rels.len(), 2);
            assert_eq!(rels[0]["endNodeId"], rels[1]["startNodeId"]);
            // The same relationship has the same key wherever it shows up.
            assert_eq!(rels[0]["id"], r["id"]);

            // A relationship with no properties is keyed by ends and type.
            let lives = &one(
                &conn,
                "MATCH (a:Person)-[r:LIVES_IN]->(c:City) RETURN a, r, c",
                json!({}),
            );
            assert_eq!(
                lives["r"]["id"],
                json!(format!(
                    "{}>{}:LIVES_IN",
                    lives["a"]["id"].as_str().unwrap(),
                    lives["c"]["id"].as_str().unwrap()
                ))
            );
            // Padding from a pattern over every table does not change it.
            let any = q(&conn, "MATCH (a:Person {name: 'Ana'})-[r]->(x) RETURN r", json!({}));
            let ids: Vec<&JsonValue> = any.iter().map(|row| &row["r"]["id"]).collect();
            assert!(ids.contains(&&r["id"]), "{:?}", ids);
            assert!(ids.contains(&&lives["r"]["id"]), "{:?}", ids);
            close(&conn);
        });
    }

    #[test]
    fn parameters_round_trip_through_the_engine() {
        engine(|| {
            let conn = open(&memory());
            let row = one(
                &conn,
                "RETURN $s AS s, $i AS i, $f AS f, $b AS b, $n AS n, $l AS l, $m AS m, $e AS e, \
                 $d AS d, $ts AS ts, $dur AS dur, $bytes AS bytes, $nan AS nan, $big AS big",
                json!({
                    "s": "olá", "i": -7, "f": 1.5, "b": true, "n": null,
                    "l": [1, 2, 3], "m": {"x": 1, "y": "z"}, "e": [],
                    "d": {"$type": "date", "value": "2001-05-06"},
                    "ts": {"$type": "dateTime", "value": "2026-12-21T12:00:00.5-03:00"},
                    "dur": {"$type": "duration", "days": 1, "seconds": 3600, "nanoseconds": 500000000},
                    "bytes": {"$type": "bytes", "base64": "AAEC"},
                    "nan": {"$type": "float", "value": "NaN"},
                    "big": {"$type": "bigInt", "value": "170141183460469231731687303715884105727"},
                }),
            );
            assert_eq!(row["s"], "olá");
            assert_eq!(row["i"], -7);
            assert_eq!(row["f"], 1.5);
            assert_eq!(row["b"], true);
            assert_eq!(row["n"], JsonValue::Null);
            assert_eq!(row["l"], json!([1, 2, 3]));
            assert_eq!(row["m"], json!({"x": 1, "y": "z"}));
            assert_eq!(row["e"], json!([]));
            assert_eq!(row["d"], json!({"$type": "date", "value": "2001-05-06"}));
            assert_eq!(
                row["ts"],
                json!({"$type": "dateTime", "value": "2026-12-21T15:00:00.500+00:00"})
            );
            assert_eq!(
                row["dur"],
                json!({"$type": "duration", "months": 0, "days": 1, "seconds": 3600, "nanoseconds": 500000000})
            );
            assert_eq!(row["bytes"], json!({"$type": "bytes", "base64": "AAEC"}));
            assert_eq!(row["nan"], json!({"$type": "float", "value": "NaN"}));
            assert_eq!(
                row["big"],
                json!({"$type": "bigInt", "value": "170141183460469231731687303715884105727"})
            );

            // Typed columns take the same parameters.
            q(
                &conn,
                "CREATE NODE TABLE Event(id INT64 PRIMARY KEY, day DATE, at TIMESTAMP, took INTERVAL, raw BLOB)",
                json!({}),
            );
            q(
                &conn,
                "CREATE (:Event {id: 1, day: $day, at: $at, took: $took, raw: $raw})",
                json!({
                    "day": {"$type": "date", "value": "2026-12-21"},
                    "at": {"$type": "localDateTime", "value": "2026-12-21T09:30:00.25"},
                    "took": {"$type": "duration", "seconds": 90},
                    "raw": {"$type": "bytes", "base64": "/w=="},
                }),
            );
            let event = &one(&conn, "MATCH (e:Event) RETURN e", json!({}))["e"]["properties"];
            assert_eq!(event["day"], json!({"$type": "date", "value": "2026-12-21"}));
            assert_eq!(
                event["at"],
                json!({"$type": "dateTime", "value": "2026-12-21T09:30:00.250+00:00"})
            );
            assert_eq!(event["took"]["seconds"], 90);
            assert_eq!(event["raw"], json!({"$type": "bytes", "base64": "/w=="}));
            close(&conn);
        });
    }

    #[test]
    fn engine_side_values() {
        engine(|| {
            let conn = open(&memory());
            let row = one(
                &conn,
                "RETURN interval('1 month 2 days 3 hours') AS i, CAST(1.25 AS DECIMAL(10,2)) AS dec, \
                 map(['a','b'],[1,2]) AS m, {x: 1, y: [1,2]} AS st, 18446744073709551615 AS u64, \
                 CAST(12 AS INT8) AS i8, CAST('2026-12-21 10:00:00+02' AS TIMESTAMP_TZ) AS tz, \
                 CAST('2026-12-21 10:00:00' AS TIMESTAMP_NS) AS ns, gen_random_uuid() AS u",
                json!({}),
            );
            // The binding folds a month into 30 days.
            assert_eq!(row["i"]["months"], 0);
            assert_eq!(row["i"]["days"], 32);
            assert_eq!(row["i"]["seconds"], 10800);
            assert_eq!(row["dec"], "1.25");
            assert_eq!(row["m"], json!({"a": 1, "b": 2}));
            assert_eq!(row["st"], json!({"x": 1, "y": [1, 2]}));
            assert_eq!(row["u64"], json!({"$type": "bigInt", "value": "18446744073709551615"}));
            assert_eq!(row["i8"], 12);
            assert_eq!(row["tz"], json!({"$type": "dateTime", "value": "2026-12-21T08:00:00+00:00"}));
            assert_eq!(row["ns"], json!({"$type": "dateTime", "value": "2026-12-21T10:00:00+00:00"}));
            assert_eq!(row["u"].as_str().unwrap().len(), 36);
            close(&conn);
        });
    }

    #[test]
    fn schema_can_be_listed() {
        engine(|| {
            let conn = open(&memory());
            social(&conn);
            let tables = q(&conn, "CALL show_tables() RETURN name, type", json!({}));
            let listed: Vec<(&str, &str)> = tables
                .iter()
                .map(|t| (t["name"].as_str().unwrap(), t["type"].as_str().unwrap()))
                .collect();
            assert_eq!(
                listed,
                [("Person", "NODE"), ("City", "NODE"), ("FOLLOWS", "REL"), ("LIVES_IN", "REL")]
            );
            let columns = q(&conn, "CALL table_info('Person') RETURN *", json!({}));
            assert_eq!(columns[0]["name"], "name");
            assert_eq!(columns[0]["type"], "STRING");
            assert_eq!(columns[0]["primary key"], true);
            assert_eq!(columns[1]["type"], "INT64");
            let ends = one(&conn, "CALL show_connection('LIVES_IN') RETURN *", json!({}));
            assert_eq!(ends["source table name"], "Person");
            assert_eq!(ends["destination table name"], "City");
            close(&conn);
        });
    }

    #[test]
    fn statements_report_no_change_count() {
        engine(|| {
            let conn = open(&memory());
            // Data definition answers with a line of text.
            let made = one(&conn, "CREATE NODE TABLE T(id INT64 PRIMARY KEY)", json!({}));
            assert_eq!(made["result"], "Table T has been created.");
            assert_eq!(rt().block_on(conn.execute("CREATE (:T {id: 1})", "")).unwrap(), 0);
            assert!(q(&conn, "CREATE (:T {id: 2})", json!({})).is_empty());
            close(&conn);
        });
    }

    #[test]
    fn a_script_runs_in_order_and_returns_the_last_rows() {
        engine(|| {
            let conn = open(&memory());
            let rows = q(
                &conn,
                "// schema first
                 CREATE NODE TABLE T(id INT64 PRIMARY KEY, note STRING);
                 CREATE (:T {id: 1, note: 'a;b'});
                 CREATE (:T {id: 2, note: \"it's // not a comment\"}); /* done */
                 MATCH (t:T) RETURN count(*) AS c;
                 // trailing comment",
                json!({}),
            );
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0]["c"], 2);
            assert_eq!(
                one(&conn, "MATCH (t:T {id: 2}) RETURN t.note AS note", json!({}))["note"],
                "it's // not a comment"
            );

            // The last statement decides the rows, even when it returns none.
            assert!(q(&conn, "RETURN 1 AS a; CREATE (:T {id: 3})", json!({})).is_empty());
            // A script cannot take parameters: the engine prepares one statement.
            let e = fail(&conn, "RETURN $x AS a; RETURN $x AS b", json!({"x": 1}));
            assert!(e.message.contains("multiple statements"), "{}", e.message);
            // Nothing to run is the engine's error to report.
            assert_eq!(fail(&conn, "  ", json!({})).code, "QUERY_ERROR");
            assert_eq!(fail(&conn, "// only a comment", json!({})).code, "QUERY_ERROR");
            close(&conn);
        });
    }

    #[test]
    fn a_script_stops_at_the_statement_that_fails() {
        engine(|| {
            let conn = open(&memory());
            let e = fail(
                &conn,
                "CREATE NODE TABLE A(id INT64 PRIMARY KEY);
                 CREATE (:Nope {id: 1});
                 CREATE NODE TABLE B(id INT64 PRIMARY KEY);",
                json!({}),
            );
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(e.message, "Binder exception: Table Nope does not exist.");

            // Outside a transaction each statement commits on its own: what
            // ran before the failure stays, what comes after never runs.
            let tables: Vec<JsonValue> = q(&conn, "CALL show_tables() RETURN name", json!({}))
                .into_iter()
                .map(|row| row["name"].clone())
                .collect();
            assert_eq!(tables, vec![json!("A")]);
            close(&conn);
        });
    }

    #[test]
    fn a_failed_statement_ends_the_transaction() {
        engine(|| {
            let conn = open(&memory());
            q(&conn, "CREATE NODE TABLE T(id INT64 PRIMARY KEY)", json!({}));
            let count = |conn: &LadybugConnector| {
                one(conn, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"].clone()
            };
            let begin = |conn: &LadybugConnector| rt().block_on(conn.begin_transaction()).unwrap();

            // A run-time failure: the engine rolls back by itself.
            begin(&conn);
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            let e = fail(&conn, "CREATE (:T {id: 1})", json!({}));
            assert_eq!(e.code, "QUERY_ERROR");
            // What follows must not run, or it would commit on its own.
            let refused = fail(&conn, "CREATE (:T {id: 2})", json!({}));
            assert_eq!(refused.code, "TRANSACTION_ERROR");
            assert!(refused.message.contains("rolled back"), "{}", refused.message);
            let refused = rt()
                .block_on(conn.execute_batch("CREATE (:T {id: $id})", "[{\"id\": 3}]"))
                .unwrap_err();
            assert_eq!(refused.code, "TRANSACTION_ERROR");
            assert_eq!(
                rt().block_on(conn.begin_transaction()).unwrap_err().code,
                "TRANSACTION_ERROR"
            );
            // The database still answers a ping.
            assert!(rt().block_on(conn.ping()).unwrap());
            // Rolling back is how the caller acknowledges it.
            rt().block_on(conn.rollback()).unwrap();
            assert_eq!(count(&conn), 0);

            // Committing instead reports that nothing was kept.
            begin(&conn);
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            fail(&conn, "MATCH (n:Nope) RETURN n", json!({}));
            let e = rt().block_on(conn.commit()).unwrap_err();
            assert_eq!(e.code, "TRANSACTION_ERROR");
            assert!(e.message.contains("nothing was committed"), "{}", e.message);
            assert_eq!(count(&conn), 0);

            // A syntax error and a refused parameter end it just the same.
            for (cypher, params) in [
                ("MATCH (t:T RETURN t", json!({})),
                ("RETURN $v AS v", json!({"v": {"$type": "point"}})),
            ] {
                begin(&conn);
                q(&conn, "CREATE (:T {id: 1})", json!({}));
                fail(&conn, cypher, params);
                assert_eq!(
                    fail(&conn, "RETURN 1 AS ok", json!({})).code,
                    "TRANSACTION_ERROR",
                    "{}",
                    cypher
                );
                rt().block_on(conn.rollback()).unwrap();
                assert_eq!(count(&conn), 0, "{}", cypher);
            }

            // A batch that fails inside a transaction takes it down with it.
            begin(&conn);
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            rt().block_on(conn.execute_batch("CREATE (:T {id: $id})", "[{\"id\": 2}, {\"id\": 1}]"))
                .unwrap_err();
            assert_eq!(fail(&conn, "RETURN 1 AS ok", json!({})).code, "TRANSACTION_ERROR");
            rt().block_on(conn.rollback()).unwrap();
            assert_eq!(count(&conn), 0);

            // And afterwards everything works again.
            begin(&conn);
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            rt().block_on(conn.commit()).unwrap();
            assert_eq!(count(&conn), 1);
            close(&conn);
        });
    }

    #[test]
    fn transaction_control_typed_as_cypher_is_tracked() {
        engine(|| {
            let conn = open(&memory());
            q(&conn, "CREATE NODE TABLE T(id INT64 PRIMARY KEY)", json!({}));
            let count = |conn: &LadybugConnector| {
                one(conn, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"].clone()
            };

            assert!(q(&conn, "BEGIN TRANSACTION", json!({})).is_empty());
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            // The dedicated call sees the transaction opened as text.
            assert_eq!(
                rt().block_on(conn.begin_transaction()).unwrap_err().code,
                "TRANSACTION_ERROR"
            );
            q(&conn, "  rollback;", json!({}));
            assert_eq!(count(&conn), 0);

            rt().block_on(conn.begin_transaction()).unwrap();
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            q(&conn, "/* keep it */ COMMIT", json!({}));
            assert_eq!(count(&conn), 1);
            assert_eq!(rt().block_on(conn.rollback()).unwrap_err().code, "TRANSACTION_ERROR");

            // A whole script can carry its own transaction.
            let e = fail(
                &conn,
                "BEGIN TRANSACTION; CREATE (:T {id: 2}); CREATE (:T {id: 1}); COMMIT;",
                json!({}),
            );
            assert_eq!(e.details.as_deref(), Some("Runtime exception"));
            q(&conn, "ROLLBACK", json!({}));
            assert_eq!(count(&conn), 1);

            q(&conn, "BEGIN TRANSACTION; CREATE (:T {id: 2}); COMMIT;", json!({}));
            assert_eq!(count(&conn), 2);
            assert_eq!(fail(&conn, "COMMIT", json!({})).code, "TRANSACTION_ERROR");
            close(&conn);
        });
    }

    #[test]
    fn errors_keep_what_the_engine_said() {
        engine(|| {
            let conn = open(&memory());
            q(&conn, "CREATE NODE TABLE T(id INT64 PRIMARY KEY)", json!({}));
            q(&conn, "CREATE (:T {id: 1})", json!({}));

            let e = fail(&conn, "MATCH (n:Nope) RETURN n", json!({}));
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(e.details.as_deref(), Some("Binder exception"));
            assert_eq!(e.message, "Binder exception: Table Nope does not exist.");

            let e = fail(&conn, "RETURN 1 +", json!({}));
            assert_eq!(e.details.as_deref(), Some("Parser exception"));

            let e = fail(&conn, "CREATE (:T {id: $id})", json!({"id": 1}));
            assert_eq!(e.details.as_deref(), Some("Runtime exception"));
            assert!(e.message.contains("duplicated primary key"), "{}", e.message);

            // The connection is still good.
            assert_eq!(one(&conn, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"], 1);
            close(&conn);
        });
    }

    #[test]
    fn transactions_commit_and_roll_back() {
        engine(|| {
            let conn = open(&memory());
            q(&conn, "CREATE NODE TABLE T(id INT64 PRIMARY KEY)", json!({}));
            let count = |conn: &LadybugConnector| {
                one(conn, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"].clone()
            };

            rt().block_on(conn.begin_transaction()).unwrap();
            q(&conn, "CREATE (:T {id: 1})", json!({}));
            // Schema changes take part in the transaction too.
            q(&conn, "CREATE NODE TABLE Gone(id INT64 PRIMARY KEY)", json!({}));
            assert_eq!(count(&conn), 1);
            let nested = rt().block_on(conn.begin_transaction()).unwrap_err();
            assert_eq!(nested.code, "TRANSACTION_ERROR");
            rt().block_on(conn.rollback()).unwrap();
            assert_eq!(count(&conn), 0);
            assert!(fail(&conn, "MATCH (g:Gone) RETURN g", json!({}))
                .message
                .contains("does not exist"));

            rt().block_on(conn.begin_transaction()).unwrap();
            q(&conn, "CREATE (:T {id: 2})", json!({}));
            rt().block_on(conn.commit()).unwrap();
            assert_eq!(count(&conn), 1);

            for stray in [rt().block_on(conn.commit()), rt().block_on(conn.rollback())] {
                assert_eq!(stray.unwrap_err().code, "TRANSACTION_ERROR");
            }
            close(&conn);
        });
    }

    #[test]
    fn batch_is_all_or_nothing() {
        engine(|| {
            let conn = open(&memory());
            q(&conn, "CREATE NODE TABLE T(id INT64 PRIMARY KEY, name STRING)", json!({}));
            let insert = "CREATE (:T {id: $id, name: $name})";
            let ran = rt()
                .block_on(conn.execute_batch(
                    insert,
                    &json!([{"id": 1, "name": "a"}, {"id": 2, "name": "b"}]).to_string(),
                ))
                .unwrap();
            assert_eq!(ran, 2);
            assert_eq!(rt().block_on(conn.execute_batch(insert, "[]")).unwrap(), 0);

            // The third set repeats a key: nothing of this batch stays.
            let e = rt()
                .block_on(conn.execute_batch(
                    insert,
                    &json!([{"id": 3, "name": "c"}, {"id": 4, "name": "d"}, {"id": 1, "name": "x"}])
                        .to_string(),
                ))
                .unwrap_err();
            assert_eq!(e.code, "QUERY_ERROR");
            assert_eq!(one(&conn, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"], 2);

            // Inside a transaction the batch joins it and leaves it open.
            rt().block_on(conn.begin_transaction()).unwrap();
            rt().block_on(conn.execute_batch(insert, &json!([{"id": 5, "name": "e"}]).to_string()))
                .unwrap();
            rt().block_on(conn.rollback()).unwrap();
            assert_eq!(one(&conn, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"], 2);
            close(&conn);
        });
    }

    #[test]
    fn read_only_refuses_writes_and_absent_files() {
        engine(|| {
            let scratch = Scratch::new("readonly");
            let conn = open(&config(&scratch.db(), false));
            social(&conn);
            close(&conn);

            let conn = open(&config(&scratch.db(), true));
            assert_eq!(one(&conn, "MATCH (p:Person) RETURN count(*) AS c", json!({}))["c"], 3);
            let e = fail(&conn, "CREATE (:City {name: 'Olinda'})", json!({}));
            assert!(e.message.contains("read-only"), "{}", e.message);
            close(&conn);

            for (path, read_only) in [
                (scratch.0.join("absent.lbug"), true),
                (scratch.0.join("no-such-dir").join("graph.lbug"), false),
            ] {
                let e = rt()
                    .block_on(LadybugConnector::open(&config(&path, read_only)))
                    .err()
                    .unwrap();
                assert_eq!(e.code, "CONNECTION_ERROR", "{}", e.message);
            }
            assert!(rt().block_on(LadybugConnector::open("not json")).is_err());
        });
    }

    #[test]
    fn opening_again_closes_the_previous_database() {
        engine(|| {
            let scratch = Scratch::new("reopen");
            let first = open(&config(&scratch.db(), false));
            q(&first, "CREATE NODE TABLE T(id INT64 PRIMARY KEY)", json!({}));
            q(&first, "CREATE (:T {id: 1})", json!({}));
            // An open transaction on the replaced connector is rolled back.
            rt().block_on(first.begin_transaction()).unwrap();
            q(&first, "CREATE (:T {id: 2})", json!({}));

            // The FFI layer opens the new connector before dropping the old
            // one; on the same file that only works because `open` closes it.
            let second = open(&config(&scratch.db(), false));
            assert_eq!(one(&second, "MATCH (t:T) RETURN count(*) AS c", json!({}))["c"], 1);
            let e = rt().block_on(first.query("RETURN 1 AS x", "")).unwrap_err();
            assert_eq!(e.code, "CONNECTION_ERROR");
            // Closing the stale one must not take the live one down.
            close(&first);
            assert_eq!(one(&second, "RETURN 1 AS x", json!({}))["x"], 1);
            close(&second);
        });
    }

    #[test]
    fn a_statement_past_its_time_limit_is_interrupted() {
        engine(|| {
            let conn = open(
                &json!({"path": ":memory:", "buffer_pool_size": POOL, "query_timeout_ms": 20})
                    .to_string(),
            );
            let e = fail(&conn, "UNWIND range(1, 400000000) AS x RETURN sum(x) AS s", json!({}));
            assert!(e.message.contains("Interrupted"), "{}", e.message);
            assert_eq!(one(&conn, "RETURN 1 AS x", json!({}))["x"], 1);
            close(&conn);
        });
    }

    // ─── Two processes on one file ───

    /// Not a test of its own: `two_processes_on_one_file` runs this binary
    /// again with `ANAKI_LADYBUG_HOLD` set, and this then holds a database
    /// open until its stdin closes.
    #[test]
    fn holder_process() {
        let Ok(spec) = std::env::var("ANAKI_LADYBUG_HOLD") else {
            return;
        };
        let (mode, path) = spec.split_once('|').unwrap();
        let config: LadybugConfig =
            serde_json::from_str(&config(Path::new(path), mode == "ro")).unwrap();
        match Session::open(&config) {
            Ok(session) => {
                println!("READY");
                std::io::stdout().flush().unwrap();
                let mut line = String::new();
                let _ = std::io::stdin().read_line(&mut line);
                drop(session);
            }
            Err(e) => {
                println!("FAILED {}", e.message);
                std::io::stdout().flush().unwrap();
            }
        }
    }

    fn hold(mode: &str, path: &Path) -> std::process::Child {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "ladybug::tests::holder_process", "--nocapture"])
            .env("ANAKI_LADYBUG_HOLD", format!("{}|{}", mode, path.display()))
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
        if std::env::var("ANAKI_LADYBUG_HOLD").is_ok() {
            return;
        }
        engine(|| {
            let scratch = Scratch::new("processes");
            let conn = open(&config(&scratch.db(), false));
            social(&conn);
            close(&conn);

            // One writer at a time: the engine locks the file.
            let writer = hold("rw", &scratch.db());
            let e = rt()
                .block_on(LadybugConnector::open(&config(&scratch.db(), false)))
                .err()
                .unwrap();
            assert_eq!(e.code, "CONNECTION_ERROR");
            assert!(e.message.contains("lock"), "{}", e.message);
            release(writer);

            // Readers share the file.
            let reader = hold("ro", &scratch.db());
            let conn = open(&config(&scratch.db(), true));
            assert_eq!(one(&conn, "MATCH (p:Person) RETURN count(*) AS c", json!({}))["c"], 3);
            close(&conn);
            release(reader);

            // And once the other process lets go, writing works again.
            let conn = open(&config(&scratch.db(), false));
            q(&conn, "CREATE (:City {name: 'Olinda'})", json!({}));
            close(&conn);
        });
    }
}
