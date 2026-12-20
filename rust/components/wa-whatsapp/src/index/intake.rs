//! A bounded intent queue and private per-message storage. A slot is one atomic KV value;
//! its owner tag prevents a collision from returning (or purging) another message's bytes.
use super::*;
use sha2::{Digest, Sha256};

pub(super) const MEDIA_INTAKE_PREFIX: &str = "ix/media-intake/";
pub(super) const MEDIA_INTAKE_CAP: usize = 64;
const ATTEMPTS: u8 = 3;

pub(super) fn media_intake_key(chat: &str, id: &str) -> String {
    format!("{MEDIA_INTAKE_PREFIX}{chat}/{id}")
}

pub(super) fn eligible(record: &Record, limit: u64) -> Option<&record::Media> {
    let media = downloadable_media(record, limit.min(seam::MAX_DOWNLOAD_BYTES)).ok()?;
    (media.size > 0
        && media.sha256.len() == 64
        && media.sha256.bytes().all(|b| b.is_ascii_hexdigit()))
    .then_some(media)
}

pub(super) async fn enqueue<S: Store>(store: &S, record: &Record) -> Result<bool, String> {
    let key = media_intake_key(&record.chat, &record.id);
    if store.get(key.as_bytes()).await?.is_some() {
        return Ok(true);
    }
    if store
        .scan(MEDIA_INTAKE_PREFIX.as_bytes(), None, MEDIA_INTAKE_CAP)
        .await?
        .len()
        >= MEDIA_INTAKE_CAP
    {
        return Ok(false);
    }
    store.set(key.as_bytes(), b"").await?;
    Ok(true)
}

fn slot(chat: &str, id: &str) -> (String, [u8; 32]) {
    let owner = Sha256::digest(media_intake_key(chat, id));
    (format!("ix/media-cache/{owner:x}"), owner.into())
}

pub(super) async fn purge_media<S: Store>(store: &S, chat: &str, id: &str) -> Result<(), String> {
    let key = media_intake_key(chat, id);
    if store.get(key.as_bytes()).await?.is_some() {
        store.del(key.as_bytes()).await?;
    }
    let (key, owner) = slot(chat, id);
    if store
        .get(key.as_bytes())
        .await?
        .is_some_and(|v| v.starts_with(&owner))
    {
        store.del(key.as_bytes()).await?;
    }
    Ok(())
}

/// Fail closed on KV errors, including errors looking up known alternate chat forms.
/// No media keys or paths leave the component via this interface.
pub(crate) async fn current<S: Store>(
    store: &S,
    chat: &str,
    id: &str,
    limit: u64,
) -> Result<Option<record::Media>, String> {
    let Some(row) = load(store, chat, id).await? else {
        return Ok(None);
    };
    let Some(media) = eligible(&row, limit) else {
        return Ok(None);
    };
    if row.chat != chat || row.id != id || tombstone_of(store, id).await?.is_some() {
        return Ok(None);
    }
    let mut form = chat.to_string();
    for _ in 0..3 {
        if pending_of(store, &form, id)
            .await?
            .is_some_and(|p| p.op == "delete")
            || (form != chat && load(store, &form, id).await?.is_some_and(|r| r.deleted))
        {
            return Ok(None);
        }
        let Some(alias) = alias_of(store, &form).await? else {
            break;
        };
        if alias == chat || alias == form {
            break;
        }
        form = alias;
    }
    // Read the primary again after checking the additional fences.
    Ok(load(store, chat, id)
        .await?
        .and_then(|r| (eligible(&r, limit) == Some(media)).then(|| media.clone())))
}

fn verified(media: &record::Media, bytes: &[u8]) -> bool {
    bytes.len() as u64 == media.size
        && bytes.len() as u64 <= seam::MAX_DOWNLOAD_BYTES
        && format!("{:x}", Sha256::digest(bytes)).eq_ignore_ascii_case(&media.sha256)
}

pub(crate) async fn retrieve<S: Store>(
    store: &S,
    chat: &str,
    id: &str,
    limit: u64,
) -> Result<Option<(record::Media, Vec<u8>)>, String> {
    let (key, owner) = slot(chat, id);
    let Some(value) = store.get(key.as_bytes()).await? else {
        return Ok(None);
    };
    let Some(bytes) = value.strip_prefix(owner.as_slice()) else {
        return Ok(None);
    };
    let Some(media) = current(store, chat, id, limit).await? else {
        return Ok(None);
    };
    Ok(verified(&media, bytes).then(|| (media, bytes.to_vec())))
}

async fn publish<S: Store>(store: &S, chat: &str, id: &str, bytes: &[u8]) -> Result<(), String> {
    let (slot, owner) = slot(chat, id);
    let mut value = owner.to_vec();
    value.extend_from_slice(bytes);
    store.set(slot.as_bytes(), &value).await
}

/// One reference per turn, rotating after each selection (including failures).
/// Publish the verified value before acknowledging; a restart in between needs no CDN fetch.
pub(crate) async fn tick<S, F, Fut>(
    store: &S,
    cursor: &mut Option<Vec<u8>>,
    limit: u64,
    republish_verified: bool,
    fetch: F,
) -> Result<(), String>
where
    S: Store,
    F: FnOnce(record::Media) -> Fut,
    Fut: std::future::Future<Output = Result<Vec<u8>, ()>>,
{
    let Some((key, state)) = store
        .scan(MEDIA_INTAKE_PREFIX.as_bytes(), cursor.clone(), 1)
        .await?
        .pop()
    else {
        *cursor = None;
        return Ok(());
    };
    *cursor = Some(key.clone());
    let Some((chat, id)) = std::str::from_utf8(&key)
        .ok()
        .and_then(|s| s.strip_prefix(MEDIA_INTAKE_PREFIX))
        .and_then(|s| s.split_once('/'))
    else {
        return store.del(&key).await;
    };
    let Some(media) = current(store, chat, id, limit).await? else {
        return store.del(&key).await;
    };
    if let Some((_, bytes)) = retrieve(store, chat, id, limit).await? {
        // If the cache committed but the independent Journal outcome did not, retry
        // publication with the same verified generation before acknowledging the intent.
        if republish_verified {
            publish(store, chat, id, &bytes).await?;
        }
        return store.del(&key).await;
    }
    let attempts = match state.as_slice() {
        [] => 0, // also the format of intents from before the worker existed
        [n] if *n < ATTEMPTS => *n,
        _ => return store.del(&key).await,
    };
    // Persist the attempt before I/O: crashes and storage refusal cannot create infinite fetches.
    store.set(&key, &[attempts + 1]).await?;
    if current(store, chat, id, limit).await?.as_ref() != Some(&media) {
        return store.del(&key).await;
    }
    match fetch(media.clone()).await {
        Ok(bytes) if verified(&media, &bytes) => {
            if current(store, chat, id, limit).await?.as_ref() == Some(&media) {
                publish(store, chat, id, &bytes).await?;
            }
            store.del(&key).await
        }
        _ => {
            log::warn!(
                "index media intake: fetch or verification failed (attempt {})",
                attempts + 1
            );
            if attempts + 1 == ATTEMPTS {
                store.del(&key).await?;
            }
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures::executor::block_on;

    const CHAT: &str = "12345@s.whatsapp.net";
    const DATA: &[u8] = b"verified media";

    fn message(id: &str) -> Record {
        Record {
            id: id.into(),
            chat: CHAT.into(),
            ts: 1,
            kind: "image".into(),
            media: Some(record::Media {
                downloadable: true,
                direct_path: "/fixture".into(),
                media_key: "11".repeat(32),
                sha256: format!("{:x}", Sha256::digest(DATA)),
                size: DATA.len() as u64,
                ..Default::default()
            }),
            ..Default::default()
        }
    }

    #[test]
    fn media_intake_keeps_two_owners_with_the_same_first_byte() {
        block_on(async {
            let store = Memory::new();
            let mut seen = std::collections::HashMap::new();
            let (a, b) = (0..=256)
                .find_map(|n| {
                    let id = n.to_string();
                    seen.insert(slot(CHAT, &id).1[0], id.clone())
                        .map(|first| (first, id))
                })
                .unwrap();
            for id in [&a, &b] {
                put(&store, &message(id)).await.unwrap();
                publish(&store, CHAT, id, DATA).await.unwrap();
            }
            assert!(retrieve(&store, CHAT, &a, 100).await.unwrap().is_some());
            purge_media(&store, CHAT, &a).await.unwrap();
            assert!(retrieve(&store, CHAT, &b, 100).await.unwrap().is_some());
        });
    }

    #[test]
    fn media_intake_reopens_after_publish_before_ack_and_fails_closed() {
        block_on(async {
            let mut store = Memory::new();
            store.media_intake_limit = Some(100);
            let row = message("one");
            put(&store, &row).await.unwrap();
            tick(&store, &mut None, 100, false, |_| async {
                Ok(DATA.to_vec())
            })
            .await
            .unwrap();
            // Reconstruct the persistent state at the crash boundary (value committed, ack absent).
            store
                .set(media_intake_key(CHAT, &row.id).as_bytes(), &[1])
                .await
                .unwrap();
            let reopened = Memory {
                keys: store.keys.clone(),
                ..Default::default()
            };
            tick(&reopened, &mut None, 100, true, |_| async {
                panic!("duplicate CDN fetch")
            })
            .await
            .unwrap();
            assert!(reopened
                .scan(MEDIA_INTAKE_PREFIX.as_bytes(), None, 1)
                .await
                .unwrap()
                .is_empty());
            assert_eq!(
                retrieve(&reopened, CHAT, "one", 100)
                    .await
                    .unwrap()
                    .unwrap()
                    .1,
                DATA
            );
            assert!(retrieve(&reopened, CHAT, "one", 1).await.unwrap().is_none());
            let (key, owner) = slot(CHAT, "one");
            let mut blob = owner.to_vec();
            blob.extend_from_slice(DATA);
            let mut corrupt = blob.clone();
            *corrupt.last_mut().unwrap() ^= 1;
            reopened.set(key.as_bytes(), &corrupt).await.unwrap();
            assert!(retrieve(&reopened, CHAT, "one", 100)
                .await
                .unwrap()
                .is_none());
            notice(&reopened, &crate::notices::Notice::revoke(CHAT, "one"))
                .await
                .unwrap();
            assert!(reopened.get(key.as_bytes()).await.unwrap().is_none());
            reopened.set(key.as_bytes(), &blob).await.unwrap(); // stale cache despite cleanup
            assert!(retrieve(&reopened, CHAT, "one", 100)
                .await
                .unwrap()
                .is_none());
        });
    }

    #[test]
    fn media_intake_discards_orphan_bounds_retries_and_rechecks_after_fetch() {
        block_on(async {
            let mut store = Memory::new();
            store.media_intake_limit = Some(100);
            let row = message("two");
            // Intent staged, then crash before the id pointer was committed.
            enqueue(&store, &row).await.unwrap();
            tick(&store, &mut None, 100, false, |_| async {
                panic!("orphan fetched")
            })
            .await
            .unwrap();
            put(&store, &row).await.unwrap();
            for _ in 0..ATTEMPTS {
                tick(&store, &mut None, 100, false, |_| async {
                    Ok(vec![0; DATA.len()])
                })
                .await
                .unwrap();
            }
            assert!(store
                .scan(MEDIA_INTAKE_PREFIX.as_bytes(), None, 1)
                .await
                .unwrap()
                .is_empty());
            assert!(retrieve(&store, CHAT, "two", 100).await.unwrap().is_none());
            put(&store, &row).await.unwrap();
            tick(&store, &mut None, 100, false, |_| async {
                notice(&store, &crate::notices::Notice::revoke(CHAT, "two"))
                    .await
                    .unwrap();
                Ok(DATA.to_vec())
            })
            .await
            .unwrap();
            assert!(store
                .get(slot(CHAT, "two").0.as_bytes())
                .await
                .unwrap()
                .is_none());
        });
    }
}
