//! Shared query execution for read and search. Count every match, but retain
//! at most one page of records. Never project the raw record (it can hold keys).
use super::*;
use serde_json::{json, Value};
use std::cmp::Reverse;
use std::collections::BTreeMap;

type Senders = Option<(Vec<String>, String)>;

pub(super) async fn resolve_senders<S: Store>(
    store: &S,
    request: &seam::Verified,
) -> Result<(Senders, Vec<Value>), String> {
    // A sender NAMED (`from: "Fernanda"`): every person chat whose name is the best match, with every address
    // that person is known by - a group message carries the member's own JID as its sender - and, inside one
    // chat, the name a member writes on their own messages for one who has no chat of their own.
    let mut senders: Option<(Vec<String>, String)> = None;
    let mut from_resolved: Vec<serde_json::Value> = Vec::new();
    if let Some(name) = request.from_name.clone() {
        let people: Vec<(u8, ChatCard, String, &'static str)> = ranked(store, &name)
            .await?
            .into_iter()
            .filter(|(_, card, _, _)| !card.group)
            .collect();
        let top = people.first().map(|(score, _, _, _)| *score).unwrap_or(0);
        let mut addresses: Vec<String> = Vec::new();
        for (_, card, matched, _) in people
            .iter()
            .filter(|(score, _, _, _)| *score == top)
            .take(seam::CONTACTS_MAX as usize)
        {
            for address in addresses_of(store, &card.chat).await? {
                if !addresses.contains(&address) {
                    addresses.push(address);
                }
            }
            from_resolved.push(serde_json::json!({"chat": card.chat, "name": matched}));
        }
        senders = Some((addresses, name));
    }
    Ok((senders, from_resolved))
}

/// Use a single index, or disjoint postings. A chat's entries already contain
/// the record, so filtering there needs no per-message lookup. For a global
/// query, intersect the first posting with the remaining tokens on the record.
pub(super) fn sources(
    request: &seam::Verified,
    chats: Option<&[String]>,
    senders: &Senders,
    tokens: &[String],
) -> Vec<String> {
    if let Some(chat) = &request.chat {
        return vec![format!("{PREFIX}m/{chat}/")];
    }
    if let Some(chats) = chats {
        return chats.iter().map(|c| format!("{PREFIX}m/{c}/")).collect();
    }
    if let Some(token) = tokens.first() {
        return vec![format!("{PREFIX}w/{token}/")];
    }
    if let Some(sender) = &request.from {
        return vec![format!("{PREFIX}s/{sender}/")];
    }
    if let Some(kind) = &request.kind {
        return vec![format!("{PREFIX}k/{kind}/")];
    }
    if request.list.kinds.is_some() || request.list.has.is_some() {
        return seam::KINDS
            .iter()
            .filter(|kind| {
                request
                    .list
                    .kinds
                    .as_ref()
                    .is_none_or(|ks| ks.iter().any(|k| k == **kind))
            })
            .filter(|kind| request.list.has.is_none() || record::media_kind(kind))
            .map(|kind| format!("{PREFIX}k/{kind}/"))
            .collect();
    }
    if let Some((addresses, _)) = senders {
        return addresses.iter().map(|a| format!("{PREFIX}s/{a}/")).collect();
    }
    // Direction alone has no posting. Scan in bounded batches, not one
    // materialized conversation per chat.
    vec![format!("{PREFIX}m/")]
}

// Best score first (zero for newest), then timestamp descending. The last two
// fields make the order total, even across chats and identical timestamps.
type Rank = (Reverse<i64>, Reverse<i64>, String, String);

pub(super) struct MessagePage<'a> {
    request: &'a seam::Verified,
    order: seam::Order,
    cursor: Option<Rank>,
    pub before: Option<(i64, Option<String>)>,
    pub merge_aliases: bool,
    seen: HashSet<String>,
    pub candidates: usize,
    pub as_of: i64,
    matched: usize,
    remaining: usize,
    groups: BTreeMap<String, usize>,
    pub rows: BTreeMap<Rank, (i64, Record)>,
}

impl<'a> MessagePage<'a> {
    pub fn new(request: &'a seam::Verified, order: seam::Order) -> Option<Self> {
        let cursor = match &request.list.cursor {
            None => None,
            Some(cursor) => Some(serde_json::from_str(cursor).ok()?),
        };
        Some(Self {
            request,
            order,
            cursor,
            before: None,
            merge_aliases: false,
            seen: HashSet::new(),
            candidates: 0,
            as_of: 0,
            matched: 0,
            remaining: 0,
            groups: BTreeMap::new(),
            rows: BTreeMap::new(),
        })
    }

    pub fn is_projected(&self) -> bool {
        self.request.list.count_only() || fields(self.request).is_some()
    }

    pub fn wants(&self, field: &str) -> bool {
        fields(self.request).is_none_or(|fs| fs.contains(&field))
    }

    pub async fn scan<S: Store>(
        &mut self,
        store: &S,
        prefix: &str,
        senders: &Senders,
        tokens: &[String],
    ) -> Result<(), String> {
        let records = prefix.starts_with("ix/m/");
        // All postings and single-chat prefixes sort on inverse time. Seek
        // straight to the inclusive end and stop at the first older row.
        // Only the global direction scan is ordered by chat first.
        let ordered = prefix != "ix/m/";
        let end = self.request.since.filter(|_| ordered).map(inv);
        let mut after = self
            .request
            .until
            .filter(|_| ordered)
            .map(|ts| format!("{prefix}{}/", inv(ts)).into_bytes());
        loop {
            let batch = store.scan(prefix.as_bytes(), after, PAGE).await?;
            let last_batch = batch.len() < PAGE;
            after = batch.last().map(|(k, _)| k.clone());
            for (key, value) in batch {
                let Some(candidate) = parse_candidate(&key) else {
                    continue;
                };
                if end.as_ref().is_some_and(|last| &candidate.inv > last) {
                    return Ok(());
                }
                let record = if records {
                    let Ok(record) = serde_json::from_slice::<Record>(&value) else {
                        continue;
                    };
                    record
                } else {
                    let Some(record) = load(store, &candidate.chat, &candidate.id).await? else {
                        continue;
                    };
                    record
                };
                self.consider(record, senders, tokens);
            }
            if last_batch {
                break;
            }
        }
        Ok(())
    }

    fn consider(&mut self, record: Record, senders: &Senders, tokens: &[String]) {
        if self.request.op == seam::Op::Read && record.kind == "reaction" {
            return;
        }
        self.candidates += 1;
        if !matches(&record, self.request) {
            return;
        }
        if let Some((addresses, name)) = senders {
            let by_address = addresses
                .iter()
                .any(|a| same_user(&record.sender, a) || same_user(&record.sender_alt, a));
            let words = record::name_words(name).len();
            let by_name =
                !record.own && words > 0 && record::words_found(name, &[record.push_name.as_str()]).0 == words;
            if !by_address && !by_name {
                return;
            }
        }
        if !tokens.is_empty() {
            let indexed = record.tokens();
            if !tokens.iter().all(|token| indexed.contains(token)) {
                return;
            }
        }
        if self.merge_aliases && !self.seen.insert(record.id.clone()) {
            return;
        }
        self.matched += 1;
        self.as_of = self.as_of.max(record.ts);
        if self.request.list.group_by.is_some() {
            *self.groups.entry(record.kind.clone()).or_default() += 1;
        }
        if self.request.list.count_only() {
            return;
        }
        if let Some((ts, id)) = &self.before {
            if record.ts > *ts || (record.ts == *ts && id.as_ref().is_none_or(|id| record.id <= *id)) {
                return;
            }
        }
        let score = if self.order == seam::Order::Relevance {
            score(&record, tokens, self.request.q.as_deref())
        } else {
            0
        };
        let relevance = if self.order == seam::Order::Relevance { score } else { 0 };
        let rank = (
            Reverse(relevance),
            Reverse(record.ts),
            record.id.clone(),
            record.chat.clone(),
        );
        if self.cursor.as_ref().is_some_and(|key| &rank <= key) {
            return;
        }
        self.remaining += 1;
        if self.rows.len() == self.request.limit as usize
            && self.rows.last_key_value().is_some_and(|(last, _)| &rank >= last)
        {
            return;
        }
        self.rows.insert(rank, (score, record));
        if self.rows.len() > self.request.limit as usize {
            self.rows.pop_last();
        }
    }

    /// The byte cap can trim the page after selection. Resume after the last
    /// *delivered* rank, even if the projection suppressed the id and timestamp.
    pub fn finish(self, mut answer: Value, rows: Vec<Value>) -> Value {
        let request = self.request;
        let read = request.op == seam::Op::Read;
        let key = if read { "messages" } else { "hits" };
        answer["matched"] = self.matched.into();
        answer["limit"] = request.limit.into();
        if let Some(group) = &request.list.group_by {
            answer["group_by"] = json!(group);
            answer["groups"] = json!(self.groups);
        }
        seam::say_limit(&mut answer, request);
        let mut n = rows.len();
        answer[key] = Value::Array(rows);
        loop {
            let last = self.rows.keys().take(n).last();
            let more = self.remaining > n;
            answer["count"] = n.into();
            answer["returned"] = n.into();
            answer["has_more"] = more.into();
            answer["truncated"] = more.into();
            answer["next_cursor"] = if more {
                json!(last.map(|rank| json!(rank).to_string()))
            } else {
                Value::Null
            };
            if read {
                if answer["header"].get("messages").is_some() {
                    answer["header"]["messages"] = n.into();
                }
                answer["next_before"] = json!(last.map(|rank| &rank.2));
            }
            answer = seam::answer(request.op, answer);
            let Some(kept) = answer[key].as_array().map(Vec::len) else {
                return answer;
            };
            if kept == n {
                return answer;
            }
            if kept == 0 {
                return seam::refusal(request.op, "row_too_large", "try view:compact or fewer fields");
            }
            n = kept;
        }
    }
}

fn fields(request: &seam::Verified) -> Option<Vec<&str>> {
    if let Some(fields) = &request.list.fields {
        return Some(fields.iter().map(String::as_str).collect());
    }
    if request.list.view.as_deref() != Some("compact") {
        return None;
    }
    Some(if request.op == seam::Op::Contacts {
        vec!["chat", "name", "type", "confidence"]
    } else {
        vec!["id", "chat", "at", "kind", "direction", "filename", "size", "mime"]
    })
}

/// Only public view fields are selectable. Short aliases expose attachment
/// metadata without a caption, digest, path, key, or a copy of the message.
pub(super) fn project(row: Value, request: &seam::Verified) -> Value {
    let Some(fields) = fields(request) else { return row };
    let mut out = json!({});
    for field in fields {
        let value = match field {
            "filename" | "size" | "mime" => row["media"].get(field),
            "own" => row["from"].get("own"),
            "direction" => {
                out[field] = if row["from"]["own"] == true {
                    "outgoing"
                } else {
                    "incoming"
                }
                .into();
                continue;
            }
            _ => row.get(field),
        };
        if let Some(value) = value {
            out[field] = value.clone();
        }
    }
    out
}
