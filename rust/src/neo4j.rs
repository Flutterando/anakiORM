use crate::connector::DatabaseConnector;
use crate::error::AnakiError;
use base64::Engine as _;
use chrono::{DateTime, FixedOffset, NaiveDate, NaiveDateTime, NaiveTime, SecondsFormat};
use neo4rs::{
    BoltDuration, BoltFloat, BoltInteger, BoltList, BoltMap, BoltNode, BoltNull, BoltPath,
    BoltPoint2D, BoltPoint3D, BoltString, BoltType, BoltUnboundedRelation,
    ConfigBuilder, Graph, Query, Row, Txn,
};
use serde_json::{Map as JsonMap, Value as JsonValue};
use std::future::Future;
use std::time::Duration;
use tokio::sync::Mutex;

/// Neo4j connector implementation using the `neo4rs` crate (Bolt 4.4).
///
/// This is not a SQL driver, but it fits the FFI contract closely: the `sql`
/// argument carries the Cypher text as is, and `params_json` is a JSON object
/// of named parameters (`{"id": 1}` for `$id`). Rows come back as JSON objects
/// keyed by the `RETURN` column names.
///
/// Graph and temporal values cross the boundary as tagged objects
/// (`{"$type":"node",...}`, `{"$type":"dateTime",...}`), in both directions for
/// the ones that are valid parameters.
///
/// Outside a transaction every statement runs as a Bolt auto-commit (implicit)
/// transaction, so `CALL { ... } IN TRANSACTIONS` works. `begin_transaction`
/// opens a real explicit transaction that the following calls run in.
///
/// Column order is NOT preserved: neo4rs stores a record in a `HashMap`, so
/// the keys of each row are emitted sorted to at least be deterministic.
pub struct Neo4jConnector {
    graph: Graph,
    txn: Mutex<Option<Txn>>,
    /// `host:port` to probe when a statement is slow to start. `None` for
    /// routed (`neo4j://`) URIs, where one address says nothing about the
    /// cluster.
    probe_addr: Option<(String, u16)>,
    connect_timeout: Duration,
}

#[derive(serde::Deserialize)]
struct Neo4jConfig {
    #[serde(default)]
    uri: Option<String>,
    #[serde(default = "default_host")]
    host: String,
    #[serde(default = "default_port")]
    port: u16,
    #[serde(default)]
    username: Option<String>,
    #[serde(default)]
    password: Option<String>,
    #[serde(default)]
    database: Option<String>,
    #[serde(default)]
    tls: bool,
    #[serde(default)]
    tls_skip_verify: bool,
    #[serde(default)]
    max_connections: Option<usize>,
    #[serde(default)]
    fetch_size: Option<usize>,
    #[serde(default)]
    connect_timeout_ms: Option<u64>,
    #[serde(default)]
    response_timeout_ms: Option<u64>,
}

fn default_host() -> String {
    "localhost".to_string()
}
fn default_port() -> u16 {
    7687
}

const DEFAULT_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

/// neo4rs applies its response timeout to every read and falls back to the
/// connection timeout, which would cap any statement at 30s. The other anaki
/// drivers put no limit on a statement, so the default here is far above any
/// real one; dead peers are still caught by the TCP keepalive.
const DEFAULT_RESPONSE_TIMEOUT: Duration = Duration::from_secs(24 * 60 * 60);

/// How long an auto-commit statement may take to start before the server is
/// probed. See [`Neo4jConnector::guarded`].
const PROBE_AFTER: Duration = Duration::from_secs(2);

// ─── Errors ───

fn is_connection_error(e: &neo4rs::Error) -> bool {
    use neo4rs::{Neo4jClientErrorKind, Neo4jErrorKind, Neo4jSecurityErrorKind};
    match e {
        neo4rs::Error::IOError { .. }
        | neo4rs::Error::UrlParseError(_)
        | neo4rs::Error::UnsupportedScheme(_)
        | neo4rs::Error::InvalidDnsName(_)
        | neo4rs::Error::ConnectionError
        | neo4rs::Error::ConnectionClosed(_)
        | neo4rs::Error::InvalidConfig
        | neo4rs::Error::UnsupportedVersion(_, _)
        | neo4rs::Error::ProtocolMismatch(_)
        | neo4rs::Error::AuthenticationError(_)
        | neo4rs::Error::RoutingTableError(_)
        | neo4rs::Error::RoutingTableRefreshFailed(_)
        | neo4rs::Error::ServerUnavailableError(_)
        | neo4rs::Error::ConnectionTimedOut => true,
        // Failing to log in, or a database that is not there, is about the
        // connection. Being refused one statement (`Security.Forbidden`) is
        // about that statement.
        neo4rs::Error::Neo4j(n) => matches!(
            n.kind(),
            Neo4jErrorKind::Client(
                Neo4jClientErrorKind::Security(
                    Neo4jSecurityErrorKind::Authentication
                        | Neo4jSecurityErrorKind::AuthorizationExpired
                        | Neo4jSecurityErrorKind::TokenExpired
                ) | Neo4jClientErrorKind::FatalDiscovery
            )
        ),
        _ => false,
    }
}

/// Message and details of a driver error. A server error keeps its Neo4j
/// status code (`Neo.ClientError.Statement.SyntaxError`) in `details`.
fn describe(e: &neo4rs::Error) -> (String, Option<String>) {
    match e {
        neo4rs::Error::Neo4j(n) => (n.message().to_string(), Some(n.code().to_string())),
        other => (other.to_string(), None),
    }
}

fn map_err(e: neo4rs::Error) -> AnakiError {
    let (message, details) = describe(&e);
    if is_connection_error(&e) {
        let mut err = AnakiError::connection(message);
        err.details = details;
        err
    } else {
        AnakiError::query(message, details)
    }
}

fn conn_err(context: &str, e: neo4rs::Error) -> AnakiError {
    let (message, details) = describe(&e);
    let mut err = AnakiError::connection(format!("{}: {}", context, message));
    err.details = details;
    err
}

fn txn_err(context: &str, e: neo4rs::Error) -> AnakiError {
    let (message, details) = describe(&e);
    let mut err = AnakiError::transaction(format!("{}: {}", context, message));
    err.details = details;
    err
}

fn bad_param(msg: impl Into<String>) -> AnakiError {
    AnakiError::query(format!("Invalid Neo4j parameter: {}", msg.into()), None)
}

fn bad_value(msg: impl Into<String>) -> AnakiError {
    AnakiError::query(
        format!("Failed to convert Neo4j value: {}", msg.into()),
        None,
    )
}

// ─── JSON -> Bolt (parameters) ───

fn json_to_bolt(v: JsonValue) -> Result<BoltType, AnakiError> {
    Ok(match v {
        JsonValue::Null => BoltType::Null(BoltNull),
        JsonValue::Bool(b) => BoltType::from(b),
        JsonValue::Number(n) => {
            if let Some(i) = n.as_i64() {
                BoltType::from(i)
            } else if n.is_u64() {
                return Err(bad_param(format!(
                    "integer {} does not fit in a 64-bit signed integer",
                    n
                )));
            } else if let Some(f) = n.as_f64() {
                BoltType::from(f)
            } else {
                return Err(bad_param(format!("unsupported number {}", n)));
            }
        }
        JsonValue::String(s) => BoltType::from(s),
        JsonValue::Array(items) => BoltType::List(BoltList::from(
            items
                .into_iter()
                .map(json_to_bolt)
                .collect::<Result<Vec<_>, _>>()?,
        )),
        JsonValue::Object(map) => match map.get("$type") {
            Some(JsonValue::String(tag)) => tagged_to_bolt(&tag.clone(), &map)?,
            Some(_) => return Err(bad_param("\"$type\" must be a string")),
            None => BoltType::Map(json_to_bolt_map(map)?),
        },
    })
}

fn json_to_bolt_map(map: JsonMap<String, JsonValue>) -> Result<BoltMap, AnakiError> {
    let mut out = BoltMap::with_capacity(map.len());
    for (k, v) in map {
        out.put(BoltString::from(k), json_to_bolt(v)?);
    }
    Ok(out)
}

fn field_str<'a>(map: &'a JsonMap<String, JsonValue>, tag: &str, key: &str) -> Result<&'a str, AnakiError> {
    map.get(key)
        .and_then(|v| v.as_str())
        .ok_or_else(|| bad_param(format!("{} needs a string \"{}\"", tag, key)))
}

fn field_i64(map: &JsonMap<String, JsonValue>, tag: &str, key: &str) -> Result<i64, AnakiError> {
    map.get(key)
        .and_then(|v| v.as_i64())
        .ok_or_else(|| bad_param(format!("{} needs an integer \"{}\"", tag, key)))
}

fn field_f64(map: &JsonMap<String, JsonValue>, tag: &str, key: &str) -> Result<f64, AnakiError> {
    map.get(key)
        .and_then(|v| v.as_f64())
        .ok_or_else(|| bad_param(format!("{} needs a number \"{}\"", tag, key)))
}

fn parse_local_date_time(s: &str) -> Result<NaiveDateTime, AnakiError> {
    NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f")
        .map_err(|e| bad_param(format!("local date-time \"{}\": {}", s, e)))
}

fn parse_time(s: &str) -> Result<NaiveTime, AnakiError> {
    NaiveTime::parse_from_str(s, "%H:%M:%S%.f")
        .map_err(|e| bad_param(format!("time \"{}\": {}", s, e)))
}

/// Converts a tagged parameter object (`{"$type": "...", ...}`).
fn tagged_to_bolt(tag: &str, map: &JsonMap<String, JsonValue>) -> Result<BoltType, AnakiError> {
    Ok(match tag {
        "date" => {
            let s = field_str(map, tag, "value")?;
            let d = NaiveDate::parse_from_str(s, "%Y-%m-%d")
                .map_err(|e| bad_param(format!("date \"{}\": {}", s, e)))?;
            BoltType::from(d)
        }
        "localTime" => BoltType::from(parse_time(field_str(map, tag, "value")?)?),
        "time" => {
            let t = parse_time(field_str(map, tag, "value")?)?;
            let secs = field_i64(map, tag, "offsetSeconds")?;
            let offset = i32::try_from(secs)
                .ok()
                .and_then(FixedOffset::east_opt)
                .ok_or_else(|| bad_param(format!("time offset {}s is out of range", secs)))?;
            BoltType::from((t, offset))
        }
        "localDateTime" => BoltType::from(parse_local_date_time(field_str(map, tag, "value")?)?),
        "dateTime" => {
            let s = field_str(map, tag, "value")?;
            let dt = DateTime::parse_from_rfc3339(s)
                .map_err(|e| bad_param(format!("date-time \"{}\": {}", s, e)))?;
            match map.get("zoneId").and_then(|v| v.as_str()) {
                // A zoned date-time travels as the wall clock of that zone.
                Some(zone) => BoltType::from((dt.naive_local(), zone)),
                None => BoltType::from(dt),
            }
        }
        "duration" => BoltType::Duration(BoltDuration::new(
            BoltInteger::new(field_i64(map, tag, "months")?),
            BoltInteger::new(field_i64(map, tag, "days")?),
            BoltInteger::new(field_i64(map, tag, "seconds")?),
            BoltInteger::new(field_i64(map, tag, "nanoseconds")?),
        )),
        "point" => {
            let sr_id = BoltInteger::new(field_i64(map, tag, "srid")?);
            let x = BoltFloat::new(field_f64(map, tag, "x")?);
            let y = BoltFloat::new(field_f64(map, tag, "y")?);
            match map.get("z") {
                Some(JsonValue::Null) | None => BoltType::Point2D(BoltPoint2D { sr_id, x, y }),
                Some(_) => BoltType::Point3D(BoltPoint3D {
                    sr_id,
                    x,
                    y,
                    z: BoltFloat::new(field_f64(map, tag, "z")?),
                }),
            }
        }
        "bytes" => {
            let s = field_str(map, tag, "base64")?;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(s)
                .map_err(|e| bad_param(format!("bytes are not valid base64: {}", e)))?;
            BoltType::from(bytes)
        }
        "float" => BoltType::from(match field_str(map, tag, "value")? {
            "NaN" => f64::NAN,
            "Infinity" => f64::INFINITY,
            "-Infinity" => f64::NEG_INFINITY,
            other => return Err(bad_param(format!("float \"{}\" is not NaN or ±Infinity", other))),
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

/// Parses `params_json` into a parameter map. Empty, `null`, `[]` and `{}`
/// all mean "no parameters"; a non-empty array is rejected because Cypher
/// parameters are named.
fn parse_params(params_json: &str) -> Result<BoltMap, AnakiError> {
    let trimmed = params_json.trim();
    if trimmed.is_empty() {
        return Ok(BoltMap::default());
    }
    let value: JsonValue = serde_json::from_str(trimmed)
        .map_err(|e| AnakiError::query("Failed to parse parameters", Some(e.to_string())))?;
    params_from_value(value)
}

fn params_from_value(value: JsonValue) -> Result<BoltMap, AnakiError> {
    match value {
        JsonValue::Null => Ok(BoltMap::default()),
        JsonValue::Array(items) if items.is_empty() => Ok(BoltMap::default()),
        JsonValue::Object(map) => json_to_bolt_map(map),
        _ => Err(AnakiError::query(
            "Neo4j parameters must be a JSON object of named parameters, e.g. {\"id\": 1} for $id",
            None,
        )),
    }
}

fn build_query(cypher: &str, params: BoltMap) -> Query {
    Query::new(cypher.to_string()).with_params(params)
}

// ─── Bolt -> JSON (results) ───

fn tagged(tag: &str) -> JsonMap<String, JsonValue> {
    let mut map = JsonMap::new();
    map.insert("$type".to_string(), JsonValue::String(tag.to_string()));
    map
}

/// Converts a map with its keys sorted: the driver hands it over as a
/// `HashMap`, whose order changes from one value to the next.
fn bolt_map_to_json(map: BoltMap) -> Result<JsonValue, AnakiError> {
    let mut entries: Vec<(String, BoltType)> =
        map.value.into_iter().map(|(k, v)| (k.value, v)).collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    let mut out = JsonMap::with_capacity(entries.len());
    for (k, v) in entries {
        out.insert(k, bolt_to_json(v)?);
    }
    Ok(JsonValue::Object(out))
}

fn float_to_json(f: f64) -> JsonValue {
    match serde_json::Number::from_f64(f) {
        Some(n) => JsonValue::Number(n),
        // JSON has no NaN/Infinity.
        None => {
            let mut map = tagged("float");
            let text = if f.is_nan() {
                "NaN"
            } else if f > 0.0 {
                "Infinity"
            } else {
                "-Infinity"
            };
            map.insert("value".to_string(), JsonValue::String(text.to_string()));
            JsonValue::Object(map)
        }
    }
}

fn labels_to_json(labels: BoltList) -> Result<JsonValue, AnakiError> {
    labels
        .value
        .into_iter()
        .map(|l| match l {
            BoltType::String(s) => Ok(JsonValue::String(s.value)),
            other => Err(bad_value(format!("node label is not a string: {:?}", other))),
        })
        .collect::<Result<Vec<_>, _>>()
        .map(JsonValue::Array)
}

fn node_to_json(node: BoltNode) -> Result<JsonValue, AnakiError> {
    let mut map = tagged("node");
    map.insert("id".to_string(), JsonValue::from(node.id.value));
    map.insert("labels".to_string(), labels_to_json(node.labels)?);
    map.insert("properties".to_string(), bolt_map_to_json(node.properties)?);
    Ok(JsonValue::Object(map))
}

fn relationship_to_json(
    id: i64,
    start: Option<i64>,
    end: Option<i64>,
    typ: String,
    properties: BoltMap,
) -> Result<JsonValue, AnakiError> {
    let mut map = tagged("relationship");
    map.insert("id".to_string(), JsonValue::from(id));
    map.insert("startNodeId".to_string(), JsonValue::from(start));
    map.insert("endNodeId".to_string(), JsonValue::from(end));
    map.insert("type".to_string(), JsonValue::String(typ));
    map.insert("properties".to_string(), bolt_map_to_json(properties)?);
    Ok(JsonValue::Object(map))
}

/// Resolves a Bolt path into its nodes and fully-qualified relationships.
///
/// On the wire a path is a list of unique nodes, a list of unique
/// relationships without endpoints, and a list of `(relationship, node)`
/// index pairs describing the walk; a negative relationship index means the
/// relationship is traversed against its direction.
fn path_to_json(path: BoltPath) -> Result<JsonValue, AnakiError> {
    let malformed = || bad_value("malformed path");
    let nodes: Vec<BoltNode> = path.nodes();
    let rels: Vec<BoltUnboundedRelation> = path.rels();
    let indices: Vec<i64> = path.indices().into_iter().map(|i| i.value).collect();
    if indices.len() % 2 != 0 {
        return Err(malformed());
    }

    let mut prev = nodes.first().ok_or_else(malformed)?;
    let mut out_nodes = vec![node_to_json(prev.clone())?];
    let mut out_rels = Vec::with_capacity(indices.len() / 2);
    for pair in indices.chunks(2) {
        let (rel_index, node_index) = (pair[0], pair[1]);
        let rel = usize::try_from(rel_index.unsigned_abs())
            .ok()
            .and_then(|i| i.checked_sub(1))
            .and_then(|i| rels.get(i))
            .ok_or_else(malformed)?;
        let next = usize::try_from(node_index)
            .ok()
            .and_then(|i| nodes.get(i))
            .ok_or_else(malformed)?;
        let (start, end) = if rel_index > 0 {
            (prev.id.value, next.id.value)
        } else {
            (next.id.value, prev.id.value)
        };
        out_rels.push(relationship_to_json(
            rel.id.value,
            Some(start),
            Some(end),
            rel.typ.value.clone(),
            rel.properties.clone(),
        )?);
        out_nodes.push(node_to_json(next.clone())?);
        prev = next;
    }

    let mut map = tagged("path");
    map.insert("nodes".to_string(), JsonValue::Array(out_nodes));
    map.insert("relationships".to_string(), JsonValue::Array(out_rels));
    Ok(JsonValue::Object(map))
}

/// The four components of a duration. Its fields are private to neo4rs, and
/// the only public conversion folds months and days into seconds, so they are
/// read back through the driver's own deserializer (a 4-tuple gets them raw).
fn duration_parts(duration: BoltDuration) -> Result<(i64, i64, i64, i64), AnakiError> {
    let row = Row::new(
        BoltList::from(vec![BoltType::from("d")]),
        BoltList::from(vec![BoltType::Duration(duration)]),
    );
    row.get::<(i64, i64, i64, i64)>("d")
        .map_err(|e| bad_value(format!("duration: {}", e)))
}

fn format_time(t: NaiveTime) -> String {
    t.format("%H:%M:%S%.f").to_string()
}

fn format_local_date_time(dt: NaiveDateTime) -> String {
    dt.format("%Y-%m-%dT%H:%M:%S%.f").to_string()
}

fn with_value(tag: &str, value: String) -> JsonMap<String, JsonValue> {
    let mut map = tagged(tag);
    map.insert("value".to_string(), JsonValue::String(value));
    map
}

fn bolt_to_json(v: BoltType) -> Result<JsonValue, AnakiError> {
    Ok(match v {
        BoltType::Null(_) => JsonValue::Null,
        BoltType::Boolean(b) => JsonValue::Bool(b.value),
        BoltType::Integer(i) => JsonValue::from(i.value),
        BoltType::Float(f) => float_to_json(f.value),
        BoltType::String(s) => JsonValue::String(s.value),
        BoltType::List(l) => JsonValue::Array(
            l.value
                .into_iter()
                .map(bolt_to_json)
                .collect::<Result<_, _>>()?,
        ),
        BoltType::Map(m) => bolt_map_to_json(m)?,
        BoltType::Node(n) => node_to_json(n)?,
        BoltType::Relation(r) => relationship_to_json(
            r.id.value,
            Some(r.start_node_id.value),
            Some(r.end_node_id.value),
            r.typ.value,
            r.properties,
        )?,
        BoltType::UnboundedRelation(r) => {
            relationship_to_json(r.id.value, None, None, r.typ.value, r.properties)?
        }
        BoltType::Path(p) => path_to_json(p)?,
        BoltType::Point2D(p) => {
            let mut map = tagged("point");
            map.insert("srid".to_string(), JsonValue::from(p.sr_id.value));
            map.insert("x".to_string(), float_to_json(p.x.value));
            map.insert("y".to_string(), float_to_json(p.y.value));
            JsonValue::Object(map)
        }
        BoltType::Point3D(p) => {
            let mut map = tagged("point");
            map.insert("srid".to_string(), JsonValue::from(p.sr_id.value));
            map.insert("x".to_string(), float_to_json(p.x.value));
            map.insert("y".to_string(), float_to_json(p.y.value));
            map.insert("z".to_string(), float_to_json(p.z.value));
            JsonValue::Object(map)
        }
        BoltType::Bytes(b) => {
            let mut map = tagged("bytes");
            map.insert(
                "base64".to_string(),
                JsonValue::String(base64::engine::general_purpose::STANDARD.encode(&b.value)),
            );
            JsonValue::Object(map)
        }
        BoltType::Duration(d) => {
            let (months, days, seconds, nanoseconds) = duration_parts(d)?;
            let mut map = tagged("duration");
            map.insert("months".to_string(), JsonValue::from(months));
            map.insert("days".to_string(), JsonValue::from(days));
            map.insert("seconds".to_string(), JsonValue::from(seconds));
            map.insert("nanoseconds".to_string(), JsonValue::from(nanoseconds));
            JsonValue::Object(map)
        }
        BoltType::Date(d) => {
            let date = NaiveDate::try_from(&d).map_err(|e| bad_value(format!("date: {}", e)))?;
            JsonValue::Object(with_value("date", date.format("%Y-%m-%d").to_string()))
        }
        BoltType::LocalTime(t) => {
            JsonValue::Object(with_value("localTime", format_time(NaiveTime::from(&t))))
        }
        BoltType::Time(t) => {
            let (time, offset) = <(NaiveTime, FixedOffset)>::from(&t);
            let mut map = with_value("time", format_time(time));
            map.insert(
                "offsetSeconds".to_string(),
                JsonValue::from(offset.local_minus_utc()),
            );
            JsonValue::Object(map)
        }
        BoltType::LocalDateTime(dt) => {
            let naive = NaiveDateTime::try_from(&dt)
                .map_err(|e| bad_value(format!("local date-time: {}", e)))?;
            JsonValue::Object(with_value("localDateTime", format_local_date_time(naive)))
        }
        BoltType::DateTime(dt) => {
            let fixed = DateTime::<FixedOffset>::try_from(&dt)
                .map_err(|e| bad_value(format!("date-time: {}", e)))?;
            JsonValue::Object(with_value(
                "dateTime",
                fixed.to_rfc3339_opts(SecondsFormat::AutoSi, false),
            ))
        }
        BoltType::DateTimeZoneId(dt) => {
            let zone = dt.tz_id().to_string();
            // Resolving the zone fails for an unknown zone name or a wall
            // clock that the zone skips or repeats; the wall clock itself is
            // still exact, so it is returned as a local date-time then.
            let mut map = match DateTime::<FixedOffset>::try_from(&dt) {
                Ok(fixed) => {
                    with_value("dateTime", fixed.to_rfc3339_opts(SecondsFormat::AutoSi, false))
                }
                Err(_) => {
                    let naive = NaiveDateTime::try_from(&dt)
                        .map_err(|e| bad_value(format!("zoned date-time: {}", e)))?;
                    with_value("localDateTime", format_local_date_time(naive))
                }
            };
            map.insert("zoneId".to_string(), JsonValue::String(zone));
            JsonValue::Object(map)
        }
    })
}

fn row_to_json(row: Row) -> Result<JsonMap<String, JsonValue>, AnakiError> {
    let mut keys: Vec<String> = row.keys().into_iter().map(|k| k.value.clone()).collect();
    keys.sort();
    let mut out = JsonMap::with_capacity(keys.len());
    for key in keys {
        let value: BoltType = row
            .get(&key)
            .map_err(|e| bad_value(format!("column \"{}\": {}", key, e)))?;
        out.insert(key, bolt_to_json(value)?);
    }
    Ok(out)
}

/// "Rows affected" has no direct Cypher equivalent: the closest honest number
/// is the total of what the statement changed.
fn total_changes(c: &neo4rs::summary::Counters) -> u64 {
    c.nodes_created
        + c.nodes_deleted
        + c.relationships_created
        + c.relationships_deleted
        + c.properties_set
        + c.labels_added
        + c.labels_removed
        + c.indexes_added
        + c.indexes_removed
        + c.constraints_added
        + c.constraints_removed
        + c.system_updates
}

// ─── Connection target ───

fn build_uri(config: &Neo4jConfig) -> String {
    if let Some(uri) = &config.uri {
        return uri.clone();
    }
    let scheme = match (config.tls, config.tls_skip_verify) {
        (true, true) => "bolt+ssc",
        (true, false) => "bolt+s",
        (false, _) => "bolt",
    };
    let host = if config.host.contains(':') && !config.host.starts_with('[') {
        format!("[{}]", config.host)
    } else {
        config.host.clone()
    };
    format!("{}://{}:{}", scheme, host, config.port)
}

/// Extracts `host:port` from a direct Bolt URI. Routed schemes return `None`.
fn probe_addr(uri: &str) -> Option<(String, u16)> {
    let rest = match uri.split_once("://") {
        Some((scheme, rest)) => {
            if !scheme.starts_with("bolt") {
                return None;
            }
            rest
        }
        None => uri,
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let authority = authority.rsplit('@').next().unwrap_or("");
    if authority.is_empty() {
        return None;
    }
    if let Some(bracketed) = authority.strip_prefix('[') {
        let (host, tail) = bracketed.split_once(']')?;
        let port = match tail.strip_prefix(':') {
            Some(p) => p.parse().ok()?,
            None => default_port(),
        };
        return Some((host.to_string(), port));
    }
    match authority.rsplit_once(':') {
        Some((host, port)) => Some((host.to_string(), port.parse().ok()?)),
        None => Some((authority.to_string(), default_port())),
    }
}

impl Neo4jConnector {
    /// Runs an auto-commit call of the driver without letting it hide an
    /// unreachable server.
    ///
    /// `Graph::run`/`Graph::execute` retry a failed connection for up to 60s
    /// before reporting it, and the FFI call blocks the Dart isolate for all
    /// that time. So when the call has not come back after a moment, the
    /// server address is probed with a plain TCP connect: if that fails the
    /// call is abandoned (nothing was sent yet) and reported as a connection
    /// error; if it succeeds the server is simply busy and the call goes on
    /// for as long as it needs.
    async fn guarded<T>(
        &self,
        fut: impl Future<Output = neo4rs::Result<T>>,
    ) -> Result<T, AnakiError> {
        let Some((host, port)) = &self.probe_addr else {
            return fut.await.map_err(map_err);
        };
        tokio::pin!(fut);
        if let Ok(result) = tokio::time::timeout(PROBE_AFTER, &mut fut).await {
            return result.map_err(map_err);
        }
        let probe = tokio::net::TcpStream::connect((host.as_str(), *port));
        match tokio::time::timeout(self.connect_timeout, probe).await {
            Ok(Ok(_)) => fut.await.map_err(map_err),
            Ok(Err(e)) => Err(AnakiError::connection(format!(
                "Neo4j server unreachable at {}:{}: {}",
                host, port, e
            ))),
            Err(_) => Err(AnakiError::connection(format!(
                "Neo4j server unreachable at {}:{}: connection timed out",
                host, port
            ))),
        }
    }

    async fn rows_in_txn(
        txn: &mut Txn,
        query: Query,
    ) -> Result<Vec<JsonMap<String, JsonValue>>, AnakiError> {
        let mut stream = txn.execute(query).await.map_err(map_err)?;
        let mut rows = Vec::new();
        while let Some(row) = stream.next(&mut *txn).await.map_err(map_err)? {
            rows.push(row_to_json(row)?);
        }
        Ok(rows)
    }
}

#[async_trait::async_trait]
impl DatabaseConnector for Neo4jConnector {
    async fn open(config_json: &str) -> Result<Self, AnakiError> {
        let config: Neo4jConfig = serde_json::from_str(config_json)
            .map_err(|e| AnakiError::connection(format!("Invalid config JSON: {}", e)))?;

        let uri = build_uri(&config);
        let connect_timeout = config
            .connect_timeout_ms
            .map(Duration::from_millis)
            .unwrap_or(DEFAULT_CONNECT_TIMEOUT);
        let response_timeout = config
            .response_timeout_ms
            .map(Duration::from_millis)
            .unwrap_or(DEFAULT_RESPONSE_TIMEOUT);

        let mut builder = ConfigBuilder::default()
            .uri(uri.as_str())
            // The builder requires both; a server with auth disabled accepts
            // empty credentials.
            .user(config.username.clone().unwrap_or_default())
            .password(config.password.clone().unwrap_or_default())
            .connection_timeout(connect_timeout)
            .response_timeout(response_timeout)
            // Never wait for ever on an exhausted pool.
            .acquire_timeout(connect_timeout);
        if let Some(db) = config.database.as_deref().filter(|db| !db.is_empty()) {
            builder = builder.db(db);
        }
        if let Some(max) = config.max_connections.filter(|max| *max > 0) {
            builder = builder.max_connections(max);
        }
        if let Some(fetch_size) = config.fetch_size.filter(|size| *size > 0) {
            builder = builder.fetch_size(fetch_size);
        }
        // `tls_skip_verify` with an explicit URI: the scheme decides whether
        // TLS is used at all, the flag only relaxes the verification.
        if config.tls_skip_verify && config.uri.is_some() {
            builder = builder.skip_ssl_validation();
        }
        let neo_config = builder
            .build()
            .map_err(|e| conn_err("Invalid Neo4j configuration", e))?;

        let graph = Graph::connect(neo_config)
            .map_err(|e| conn_err("Failed to connect to Neo4j", e))?;

        // `Graph::connect` is lazy. Check the address, the credentials and the
        // database now, through an explicit transaction: unlike the
        // auto-commit path it is never retried, so a wrong host fails fast.
        let mut txn = graph
            .start_txn()
            .await
            .map_err(|e| conn_err("Failed to connect to Neo4j", e))?;
        txn.run(Query::new("RETURN 1".to_string()))
            .await
            .map_err(|e| conn_err("Failed to connect to Neo4j", e))?;
        txn.rollback()
            .await
            .map_err(|e| conn_err("Failed to connect to Neo4j", e))?;

        Ok(Self {
            graph,
            txn: Mutex::new(None),
            probe_addr: probe_addr(&uri),
            connect_timeout,
        })
    }

    async fn close(&self) -> Result<(), AnakiError> {
        // An open transaction is rolled back; the pool closes its connections
        // when the connector is dropped right after this call.
        if let Some(txn) = self.txn.lock().await.take() {
            let _ = txn.rollback().await;
        }
        Ok(())
    }

    async fn query(
        &self,
        sql: &str,
        params_json: &str,
    ) -> Result<Vec<JsonMap<String, JsonValue>>, AnakiError> {
        let query = build_query(sql, parse_params(params_json)?);
        let mut guard = self.txn.lock().await;
        if let Some(txn) = guard.as_mut() {
            return Self::rows_in_txn(txn, query).await;
        }

        let mut stream = self.guarded(self.graph.execute(query)).await?;
        let mut rows = Vec::new();
        while let Some(row) = stream.next().await.map_err(map_err)? {
            rows.push(row_to_json(row)?);
        }
        Ok(rows)
    }

    async fn execute(&self, sql: &str, params_json: &str) -> Result<u64, AnakiError> {
        let query = build_query(sql, parse_params(params_json)?);
        let mut guard = self.txn.lock().await;
        let summary = match guard.as_mut() {
            Some(txn) => txn.run(query).await.map_err(map_err)?,
            None => self.guarded(self.graph.run(query)).await?,
        };
        Ok(total_changes(summary.stats()))
    }

    /// Runs the same statement once per parameter map, all or nothing: inside
    /// the open transaction if there is one, otherwise in one of its own.
    async fn execute_batch(
        &self,
        sql: &str,
        params_list_json: &str,
    ) -> Result<u64, AnakiError> {
        let list: Vec<JsonValue> = serde_json::from_str(params_list_json).map_err(|e| {
            AnakiError::query("Failed to parse batch parameters", Some(e.to_string()))
        })?;
        let queries = list
            .into_iter()
            .map(|params| Ok(build_query(sql, params_from_value(params)?)))
            .collect::<Result<Vec<Query>, AnakiError>>()?;
        if queries.is_empty() {
            return Ok(0);
        }

        let mut guard = self.txn.lock().await;
        if let Some(txn) = guard.as_mut() {
            let mut total = 0u64;
            for query in queries {
                total += total_changes(txn.run(query).await.map_err(map_err)?.stats());
            }
            return Ok(total);
        }

        let mut txn = self.graph.start_txn().await.map_err(map_err)?;
        let mut total = 0u64;
        for query in queries {
            match txn.run(query).await {
                Ok(summary) => total += total_changes(summary.stats()),
                Err(e) => {
                    let _ = txn.rollback().await;
                    return Err(map_err(e));
                }
            }
        }
        txn.commit()
            .await
            .map_err(|e| txn_err("Failed to commit batch", e))?;
        Ok(total)
    }

    async fn begin_transaction(&self) -> Result<(), AnakiError> {
        let mut guard = self.txn.lock().await;
        if guard.is_some() {
            return Err(AnakiError::transaction("Transaction already in progress"));
        }
        let txn = self
            .graph
            .start_txn()
            .await
            .map_err(|e| txn_err("Failed to begin transaction", e))?;
        *guard = Some(txn);
        Ok(())
    }

    async fn commit(&self) -> Result<(), AnakiError> {
        match self.txn.lock().await.take() {
            Some(txn) => txn
                .commit()
                .await
                .map(|_| ())
                .map_err(|e| txn_err("Failed to commit transaction", e)),
            None => Err(AnakiError::transaction("No active transaction")),
        }
    }

    async fn rollback(&self) -> Result<(), AnakiError> {
        match self.txn.lock().await.take() {
            Some(txn) => txn
                .rollback()
                .await
                .map_err(|e| txn_err("Failed to rollback", e)),
            None => Err(AnakiError::transaction("No active transaction")),
        }
    }

    async fn ping(&self) -> Result<bool, AnakiError> {
        let probe = || Query::new("RETURN 1".to_string());
        let mut guard = self.txn.lock().await;
        // With a transaction open the check goes through it: its connection is
        // the one that matters, and the pool may have no other to give.
        if let Some(txn) = guard.as_mut() {
            return Ok(txn.run(probe()).await.is_ok());
        }
        let Ok(mut txn) = self.graph.start_txn().await else {
            return Ok(false);
        };
        let alive = txn.run(probe()).await.is_ok();
        let _ = txn.rollback().await;
        Ok(alive)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn round_trip(v: JsonValue) -> JsonValue {
        bolt_to_json(json_to_bolt(v).unwrap()).unwrap()
    }

    #[test]
    fn plain_values_round_trip() {
        let v = json!({"a": 1, "b": [true, null, "x", 1.5], "c": {"d": -7}});
        assert_eq!(round_trip(v.clone()), v);
    }

    #[test]
    fn tagged_values_round_trip() {
        for v in [
            json!({"$type": "date", "value": "2024-01-31"}),
            json!({"$type": "localTime", "value": "12:34:56.789"}),
            json!({"$type": "time", "value": "12:34:56", "offsetSeconds": 3600}),
            json!({"$type": "localDateTime", "value": "2024-01-31T12:34:56.000001"}),
            json!({"$type": "dateTime", "value": "2024-01-31T12:34:56.789+01:00"}),
            json!({"$type": "dateTime", "value": "2024-07-01T12:00:00+02:00", "zoneId": "Europe/Paris"}),
            json!({"$type": "duration", "months": 14, "days": 3, "seconds": 61, "nanoseconds": 5}),
            json!({"$type": "point", "srid": 4326, "x": 1.5, "y": -2.5}),
            json!({"$type": "point", "srid": 4979, "x": 1.5, "y": -2.5, "z": 9.0}),
            json!({"$type": "bytes", "base64": "AAEC/w=="}),
            json!({"$type": "float", "value": "-Infinity"}),
        ] {
            assert_eq!(round_trip(v.clone()), v, "{}", v);
        }
    }

    #[test]
    fn nan_survives_as_tagged_float() {
        let out = round_trip(json!({"$type": "float", "value": "NaN"}));
        assert_eq!(out, json!({"$type": "float", "value": "NaN"}));
    }

    #[test]
    fn rejects_bad_parameters() {
        assert!(json_to_bolt(json!(u64::MAX)).is_err());
        assert!(json_to_bolt(json!({"$type": "node", "id": 1})).is_err());
        assert!(json_to_bolt(json!({"$type": "nope"})).is_err());
        assert!(json_to_bolt(json!({"$type": "date", "value": "31/01/2024"})).is_err());
        assert!(parse_params("[1, 2]").is_err());
        assert!(parse_params("\"x\"").is_err());
    }

    #[test]
    fn empty_parameters_are_accepted() {
        for p in ["", "  ", "null", "[]", "{}"] {
            assert!(parse_params(p).unwrap().value.is_empty(), "{:?}", p);
        }
    }

    #[test]
    fn map_keys_are_sorted() {
        let out = round_trip(json!({"z": 1, "a": 2, "m": 3}));
        let keys: Vec<&String> = out.as_object().unwrap().keys().collect();
        assert_eq!(keys, ["a", "m", "z"]);
    }

    #[test]
    fn builds_uri_from_parts() {
        let cfg = |json: JsonValue| serde_json::from_value::<Neo4jConfig>(json).unwrap();
        assert_eq!(build_uri(&cfg(json!({}))), "bolt://localhost:7687");
        assert_eq!(
            build_uri(&cfg(json!({"host": "db", "port": 17687, "tls": true}))),
            "bolt+s://db:17687"
        );
        assert_eq!(
            build_uri(&cfg(json!({"host": "::1", "tls": true, "tls_skip_verify": true}))),
            "bolt+ssc://[::1]:7687"
        );
        assert_eq!(
            build_uri(&cfg(json!({"uri": "neo4j://cluster:7687", "host": "ignored"}))),
            "neo4j://cluster:7687"
        );
    }

    #[test]
    fn probe_address_only_for_direct_uris() {
        assert_eq!(probe_addr("bolt://db:17687"), Some(("db".into(), 17687)));
        assert_eq!(probe_addr("bolt+s://db"), Some(("db".into(), 7687)));
        assert_eq!(probe_addr("bolt://u:p@db:1/x?y=1"), Some(("db".into(), 1)));
        assert_eq!(probe_addr("bolt://[::1]:7688"), Some(("::1".into(), 7688)));
        assert_eq!(probe_addr("127.0.0.1:7687"), Some(("127.0.0.1".into(), 7687)));
        assert_eq!(probe_addr("neo4j://cluster:7687"), None);
        assert_eq!(probe_addr("neo4j+s://cluster"), None);
    }
}

/// Tests against a real server. They only run when `ANAKI_NEO4J_TEST_URI` is
/// set (e.g. `bolt://127.0.0.1:17687`), with `ANAKI_NEO4J_TEST_USER`
/// (default `neo4j`) and `ANAKI_NEO4J_TEST_PASSWORD`.
#[cfg(test)]
mod live_tests {
    use super::*;
    use serde_json::json;

    fn target() -> Option<String> {
        std::env::var("ANAKI_NEO4J_TEST_URI").ok()
    }

    fn config(uri: &str) -> String {
        json!({
            "uri": uri,
            "username": std::env::var("ANAKI_NEO4J_TEST_USER").unwrap_or_else(|_| "neo4j".into()),
            "password": std::env::var("ANAKI_NEO4J_TEST_PASSWORD").unwrap_or_default(),
            "connect_timeout_ms": 5000,
        })
        .to_string()
    }

    /// Runs `body` on a connected connector, or skips when no server is configured.
    fn live<F, Fut>(body: F)
    where
        F: FnOnce(Neo4jConnector) -> Fut,
        Fut: Future<Output = ()>,
    {
        let Some(uri) = target() else {
            eprintln!("skipped: ANAKI_NEO4J_TEST_URI is not set");
            return;
        };
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let conn = Neo4jConnector::open(&config(&uri)).await.unwrap();
            body(conn).await;
        });
    }

    async fn one(conn: &Neo4jConnector, cypher: &str, params: JsonValue) -> JsonValue {
        let mut rows = conn.query(cypher, &params.to_string()).await.unwrap();
        assert_eq!(rows.len(), 1, "{}", cypher);
        JsonValue::Object(rows.remove(0))
    }

    async fn wipe(conn: &Neo4jConnector, label: &str) {
        conn.execute(&format!("MATCH (n:{}) DETACH DELETE n", label), "")
            .await
            .unwrap();
    }

    #[test]
    fn opens_and_pings() {
        live(|conn| async move {
            assert!(conn.ping().await.unwrap());
            conn.close().await.unwrap();
        });
    }

    #[test]
    fn plain_values() {
        live(|conn| async move {
            let row = one(
                &conn,
                "RETURN 1 AS i, 1.5 AS f, 'x' AS s, true AS b, null AS n, [1, 'a'] AS l, {z: 1, a: 2} AS m, 9007199254740993 AS big",
                json!({}),
            )
            .await;
            assert_eq!(
                row,
                json!({"b": true, "big": 9007199254740993i64, "f": 1.5, "i": 1, "l": [1, "a"], "m": {"a": 2, "z": 1}, "n": null, "s": "x"})
            );
            let keys: Vec<&String> = row.as_object().unwrap().keys().collect();
            assert_eq!(keys, ["b", "big", "f", "i", "l", "m", "n", "s"]);
        });
    }

    #[test]
    fn server_side_temporal_and_spatial_values() {
        live(|conn| async move {
            let row = one(
                &conn,
                "RETURN date('2024-01-31') AS d, \
                 localtime('12:34:56.789') AS lt, \
                 time('12:34:56+01:00') AS t, \
                 localdatetime('2024-01-31T12:34:56.000001') AS ldt, \
                 datetime('2024-01-31T12:34:56.789+01:00') AS dt, \
                 datetime('2024-07-01T12:00:00[Europe/Paris]') AS zdt, \
                 duration('P14M3DT61.000000005S') AS dur, \
                 point({x: 1.5, y: -2.5}) AS p2, \
                 point({longitude: 1.5, latitude: -2.5, height: 9.0}) AS p3",
                json!({}),
            )
            .await;
            assert_eq!(row["d"], json!({"$type": "date", "value": "2024-01-31"}));
            assert_eq!(row["lt"], json!({"$type": "localTime", "value": "12:34:56.789"}));
            assert_eq!(row["t"], json!({"$type": "time", "value": "12:34:56", "offsetSeconds": 3600}));
            assert_eq!(row["ldt"], json!({"$type": "localDateTime", "value": "2024-01-31T12:34:56.000001"}));
            assert_eq!(row["dt"], json!({"$type": "dateTime", "value": "2024-01-31T12:34:56.789+01:00"}));
            assert_eq!(
                row["zdt"],
                json!({"$type": "dateTime", "value": "2024-07-01T12:00:00+02:00", "zoneId": "Europe/Paris"})
            );
            assert_eq!(
                row["dur"],
                json!({"$type": "duration", "months": 14, "days": 3, "seconds": 61, "nanoseconds": 5})
            );
            assert_eq!(row["p2"], json!({"$type": "point", "srid": 7203, "x": 1.5, "y": -2.5}));
            assert_eq!(row["p3"], json!({"$type": "point", "srid": 4979, "x": 1.5, "y": -2.5, "z": 9.0}));
        });
    }

    #[test]
    fn parameters_round_trip_through_the_server() {
        live(|conn| async move {
            for v in [
                json!(42),
                json!(-1.25),
                json!("ação"),
                json!([1, [2, 3], {"k": null}]),
                json!({"nested": {"list": [true, false]}}),
                json!({"$type": "date", "value": "2024-01-31"}),
                json!({"$type": "localTime", "value": "12:34:56.789"}),
                json!({"$type": "time", "value": "12:34:56", "offsetSeconds": -10800}),
                json!({"$type": "localDateTime", "value": "2024-01-31T12:34:56.000001"}),
                json!({"$type": "dateTime", "value": "2024-01-31T12:34:56.789+01:00"}),
                json!({"$type": "dateTime", "value": "2024-07-01T12:00:00+02:00", "zoneId": "Europe/Paris"}),
                json!({"$type": "duration", "months": 14, "days": 3, "seconds": 61, "nanoseconds": 5}),
                json!({"$type": "point", "srid": 4326, "x": 1.5, "y": -2.5}),
                json!({"$type": "point", "srid": 9157, "x": 1.5, "y": -2.5, "z": 9.0}),
                json!({"$type": "bytes", "base64": "AAEC/w=="}),
                json!({"$type": "float", "value": "Infinity"}),
            ] {
                let row = one(&conn, "RETURN $p AS p", json!({"p": v.clone()})).await;
                assert_eq!(row["p"], v, "{}", v);
            }
            // The server must see real temporal types, not strings.
            let row = one(
                &conn,
                "RETURN $d.year AS year, $dt.epochMillis AS ms, $dur.months AS months",
                json!({
                    "d": {"$type": "date", "value": "2024-01-31"},
                    "dt": {"$type": "dateTime", "value": "1970-01-01T01:00:01+01:00"},
                    "dur": {"$type": "duration", "months": 14, "days": 0, "seconds": 0, "nanoseconds": 0},
                }),
            )
            .await;
            assert_eq!(row, json!({"months": 14, "ms": 1000, "year": 2024}));
        });
    }

    #[test]
    fn nodes_relationships_and_paths() {
        live(|conn| async move {
            let label = "AnakiGraphTest";
            wipe(&conn, label).await;
            let row = one(
                &conn,
                &format!(
                    "CREATE (a:{l}:Extra {{name: 'a'}})-[r:KNOWS {{since: 2020}}]->(b:{l} {{name: 'b'}}) RETURN a, r, b",
                    l = label
                ),
                json!({}),
            )
            .await;
            let (a, r, b) = (&row["a"], &row["r"], &row["b"]);
            assert_eq!(a["$type"], "node");
            assert_eq!(a["properties"], json!({"name": "a"}));
            let mut labels: Vec<&str> = a["labels"].as_array().unwrap().iter().map(|l| l.as_str().unwrap()).collect();
            labels.sort();
            assert_eq!(labels, ["AnakiGraphTest", "Extra"]);
            assert_eq!(r["$type"], "relationship");
            assert_eq!(r["type"], "KNOWS");
            assert_eq!(r["properties"], json!({"since": 2020}));
            assert_eq!(r["startNodeId"], a["id"]);
            assert_eq!(r["endNodeId"], b["id"]);

            // Walked against the relationship direction: endpoints stay a -> b.
            for cypher in [
                format!("MATCH p = (a:{l} {{name: 'a'}})-[:KNOWS]->(b) RETURN p", l = label),
                format!("MATCH p = (b:{l} {{name: 'b'}})<-[:KNOWS]-(a) RETURN p", l = label),
            ] {
                let p = &one(&conn, &cypher, json!({})).await["p"];
                assert_eq!(p["$type"], "path");
                assert_eq!(p["nodes"].as_array().unwrap().len(), 2);
                let rels = p["relationships"].as_array().unwrap();
                assert_eq!(rels.len(), 1);
                assert_eq!(rels[0]["id"], r["id"]);
                assert_eq!(rels[0]["startNodeId"], a["id"], "{}", cypher);
                assert_eq!(rels[0]["endNodeId"], b["id"], "{}", cypher);
            }
            wipe(&conn, label).await;
        });
    }

    #[test]
    fn execute_counts_changes() {
        live(|conn| async move {
            let label = "AnakiExecTest";
            wipe(&conn, label).await;
            // 1 node + 1 label + 1 property.
            let n = conn
                .execute(&format!("CREATE (n:{} {{name: $name}})", label), r#"{"name": "x"}"#)
                .await
                .unwrap();
            assert_eq!(n, 3);
            let n = conn
                .execute(&format!("MATCH (n:{}) SET n.age = 1", label), "")
                .await
                .unwrap();
            assert_eq!(n, 1);
            assert_eq!(conn.execute("RETURN 1", "").await.unwrap(), 0);
            let n = conn
                .execute(&format!("MATCH (n:{}) DETACH DELETE n", label), "")
                .await
                .unwrap();
            assert_eq!(n, 1);
        });
    }

    #[test]
    fn transactions_commit_and_roll_back() {
        live(|conn| async move {
            let label = "AnakiTxnTest";
            wipe(&conn, label).await;
            let count = format!("MATCH (n:{}) RETURN count(n) AS c", label);
            let create = format!("CREATE (n:{})", label);

            conn.begin_transaction().await.unwrap();
            assert!(conn.begin_transaction().await.is_err());
            conn.execute(&create, "").await.unwrap();
            // Visible inside the transaction, and the connection stays usable.
            assert_eq!(one(&conn, &count, json!({})).await["c"], 1);
            assert!(conn.ping().await.unwrap());
            conn.rollback().await.unwrap();
            assert_eq!(one(&conn, &count, json!({})).await["c"], 0);

            conn.begin_transaction().await.unwrap();
            conn.execute(&create, "").await.unwrap();
            conn.commit().await.unwrap();
            assert_eq!(one(&conn, &count, json!({})).await["c"], 1);

            assert_eq!(conn.commit().await.unwrap_err().code, "TRANSACTION_ERROR");
            assert_eq!(conn.rollback().await.unwrap_err().code, "TRANSACTION_ERROR");

            // A failed statement leaves a transaction that can still be rolled back.
            conn.begin_transaction().await.unwrap();
            conn.execute(&create, "").await.unwrap();
            assert!(conn.query("THIS IS NOT CYPHER", "").await.is_err());
            conn.rollback().await.unwrap();
            assert_eq!(one(&conn, &count, json!({})).await["c"], 1);
            wipe(&conn, label).await;
        });
    }

    #[test]
    fn batch_is_all_or_nothing() {
        live(|conn| async move {
            let label = "AnakiBatchTest";
            wipe(&conn, label).await;
            let count = format!("MATCH (n:{}) RETURN count(n) AS c", label);
            let create = format!("CREATE (n:{} {{v: $v}})", label);

            let n = conn
                .execute_batch(&create, r#"[{"v": 1}, {"v": 2}, {"v": 3}]"#)
                .await
                .unwrap();
            assert_eq!(n, 9);
            assert_eq!(one(&conn, &count, json!({})).await["c"], 3);
            assert_eq!(conn.execute_batch(&create, "[]").await.unwrap(), 0);

            // The third entry fails (a map is not a property value): nothing is kept.
            let failing = r#"[{"v": 10}, {"v": 11}, {"v": {"a": 1}}]"#;
            assert!(conn.execute_batch(&create, failing).await.is_err());
            assert_eq!(one(&conn, &count, json!({})).await["c"], 3);
            wipe(&conn, label).await;
        });
    }

    #[test]
    fn implicit_transactions_allow_call_in_transactions() {
        live(|conn| async move {
            let label = "AnakiImplicitTest";
            wipe(&conn, label).await;
            conn.execute(
                &format!(
                    "UNWIND range(1, 10) AS i CALL {{ WITH i CREATE (:{} {{i: i}}) }} IN TRANSACTIONS OF 3 ROWS",
                    label
                ),
                "",
            )
            .await
            .unwrap();
            let c = one(&conn, &format!("MATCH (n:{}) RETURN count(n) AS c", label), json!({})).await;
            assert_eq!(c["c"], 10);
            wipe(&conn, label).await;
        });
    }

    #[test]
    fn many_rows_cross_the_fetch_size() {
        live(|conn| async move {
            let rows = conn.query("UNWIND range(1, 1000) AS i RETURN i", "").await.unwrap();
            assert_eq!(rows.len(), 1000);
            assert_eq!(rows[999]["i"], 1000);
            conn.begin_transaction().await.unwrap();
            let rows = conn.query("UNWIND range(1, 1000) AS i RETURN i", "").await.unwrap();
            assert_eq!(rows.len(), 1000);
            conn.rollback().await.unwrap();
        });
    }

    #[test]
    fn server_errors_keep_their_code() {
        live(|conn| async move {
            let err = conn.query("RETURN", "").await.unwrap_err();
            assert_eq!(err.code, "QUERY_ERROR");
            assert_eq!(err.details.as_deref(), Some("Neo.ClientError.Statement.SyntaxError"));
            // The connection is still good afterwards.
            assert_eq!(one(&conn, "RETURN 1 AS x", json!({})).await["x"], 1);
            let err = conn.execute("RETURN", "").await.unwrap_err();
            assert_eq!(err.code, "QUERY_ERROR");
            assert_eq!(one(&conn, "RETURN 1 AS x", json!({})).await["x"], 1);
        });
    }

    /// Opens through a local TCP forwarder, then takes the forwarder away:
    /// the next statement must report the outage after the probe, not after
    /// the driver's 60s of connection retries.
    #[test]
    fn outage_is_reported_without_waiting_for_the_driver_retries() {
        let Some(uri) = target() else {
            eprintln!("skipped: ANAKI_NEO4J_TEST_URI is not set");
            return;
        };
        let Some((host, port)) = probe_addr(&uri) else {
            eprintln!("skipped: not a direct bolt URI");
            return;
        };
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let proxy_port = listener.local_addr().unwrap().port();
            let forwarder = tokio::spawn(async move {
                // Owned by this task: aborting it drops every forwarded connection.
                let mut connections = tokio::task::JoinSet::new();
                loop {
                    let (mut inbound, _) = listener.accept().await.unwrap();
                    let upstream = (host.clone(), port);
                    connections.spawn(async move {
                        let mut outbound = tokio::net::TcpStream::connect(upstream).await.unwrap();
                        let _ = tokio::io::copy_bidirectional(&mut inbound, &mut outbound).await;
                    });
                }
            });

            let conn = Neo4jConnector::open(&config(&format!("bolt://127.0.0.1:{}", proxy_port)))
                .await
                .unwrap();
            assert_eq!(one(&conn, "RETURN 1 AS x", json!({})).await["x"], 1);

            forwarder.abort();
            let _ = forwarder.await;

            for attempt in ["query", "execute", "query"] {
                let started = std::time::Instant::now();
                let err = match attempt {
                    "query" => conn.query("RETURN 1 AS x", "").await.err().unwrap(),
                    _ => conn.execute("RETURN 1", "").await.err().unwrap(),
                };
                assert_eq!(err.code, "CONNECTION_ERROR", "{}: {}", attempt, err.message);
                assert!(
                    started.elapsed() < Duration::from_secs(15),
                    "{} took {:?}",
                    attempt,
                    started.elapsed()
                );
            }
            assert!(!conn.ping().await.unwrap());
            assert_eq!(conn.begin_transaction().await.unwrap_err().code, "TRANSACTION_ERROR");
        });
    }

    /// A statement that waits on a lock for longer than both the probe delay
    /// and the connect timeout must simply be waited for.
    #[test]
    fn slow_statements_are_not_cut_short() {
        let Some(uri) = target() else {
            eprintln!("skipped: ANAKI_NEO4J_TEST_URI is not set");
            return;
        };
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let label = "AnakiSlowTest";
            let mut quick = serde_json::from_str::<JsonValue>(&config(&uri)).unwrap();
            quick["connect_timeout_ms"] = json!(1000);
            let holder = std::sync::Arc::new(Neo4jConnector::open(&config(&uri)).await.unwrap());
            let waiter = Neo4jConnector::open(&quick.to_string()).await.unwrap();
            wipe(&waiter, label).await;
            waiter.execute(&format!("CREATE (:{} {{v: 0}})", label), "").await.unwrap();

            // `holder` locks the node inside a transaction and lets go after 4s.
            let set = format!("MATCH (n:{}) SET n.v = n.v + 1", label);
            holder.begin_transaction().await.unwrap();
            holder.execute(&set, "").await.unwrap();
            let release = {
                let holder = holder.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_secs(4)).await;
                    holder.commit().await.unwrap();
                })
            };

            let started = std::time::Instant::now();
            assert_eq!(waiter.execute(&set, "").await.unwrap(), 1);
            assert!(started.elapsed() >= Duration::from_secs(3), "{:?}", started.elapsed());
            release.await.unwrap();

            let v = one(&waiter, &format!("MATCH (n:{}) RETURN n.v AS v", label), json!({})).await;
            assert_eq!(v["v"], 2);
            wipe(&waiter, label).await;
        });
    }

    #[test]
    fn bad_credentials_and_dead_ports_fail_fast() {
        let Some(uri) = target() else {
            eprintln!("skipped: ANAKI_NEO4J_TEST_URI is not set");
            return;
        };
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let started = std::time::Instant::now();
            let bad_auth = json!({"uri": uri, "username": "neo4j", "password": "definitely-wrong"});
            let err = Neo4jConnector::open(&bad_auth.to_string()).await.err().unwrap();
            assert_eq!(err.code, "CONNECTION_ERROR", "{}", err.message);

            let dead = json!({"host": "127.0.0.1", "port": 1, "connect_timeout_ms": 3000});
            let err = Neo4jConnector::open(&dead.to_string()).await.err().unwrap();
            assert_eq!(err.code, "CONNECTION_ERROR", "{}", err.message);
            assert!(started.elapsed() < Duration::from_secs(10), "{:?}", started.elapsed());
        });
    }
}
