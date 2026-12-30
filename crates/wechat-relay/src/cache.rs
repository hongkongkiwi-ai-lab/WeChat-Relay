use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use chrono::Utc;
use rusqlite::{Connection, params};
use serde::Serialize;
use wechat_protocol::{ChatMessage, ChatSession, MessageSender, SearchHit};

#[derive(Debug, Clone, Serialize)]
pub struct CacheStats {
    pub db_path: String,
    pub total_chats: usize,
    pub total_messages: usize,
}

#[derive(Clone)]
pub struct RelayCache {
    conn: Arc<Mutex<Connection>>,
    db_path: PathBuf,
}

impl RelayCache {
    pub fn open(path: impl AsRef<Path>) -> rusqlite::Result<Self> {
        let db_path = path.as_ref().to_path_buf();
        if let Some(parent) = db_path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let conn = Connection::open(&db_path)?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA busy_timeout = 5000;
             CREATE TABLE IF NOT EXISTS cached_chats (
                 pid INTEGER NOT NULL,
                 name TEXT NOT NULL,
                 unread INTEGER NOT NULL DEFAULT 0,
                 unread_count INTEGER,
                 muted INTEGER NOT NULL DEFAULT 0,
                 pinned INTEGER NOT NULL DEFAULT 0,
                 mentioned_me INTEGER NOT NULL DEFAULT 0,
                 has_draft INTEGER NOT NULL DEFAULT 0,
                 time TEXT,
                 preview TEXT,
                 is_active INTEGER NOT NULL DEFAULT 0,
                 sort_order INTEGER NOT NULL DEFAULT 0,
                 updated_at TEXT NOT NULL,
                 PRIMARY KEY (pid, name)
             );
             CREATE TABLE IF NOT EXISTS cached_messages (
                 id INTEGER PRIMARY KEY AUTOINCREMENT,
                 pid INTEGER NOT NULL,
                 chat_name TEXT NOT NULL,
                 dedup_key TEXT NOT NULL,
                 sender TEXT NOT NULL,
                 sender_name TEXT,
                 text TEXT NOT NULL,
                 msg_type TEXT,
                 time TEXT,
                 is_voice INTEGER NOT NULL DEFAULT 0,
                 voice_transcribed INTEGER NOT NULL DEFAULT 0,
                 voice_duration_sec INTEGER,
                 quoted_text TEXT,
                 created_at TEXT NOT NULL,
                 UNIQUE(pid, chat_name, dedup_key)
             );
             CREATE INDEX IF NOT EXISTS idx_cached_messages_lookup
                 ON cached_messages(pid, chat_name, id DESC);
             CREATE INDEX IF NOT EXISTS idx_cached_messages_text
                 ON cached_messages(text);
             CREATE VIRTUAL TABLE IF NOT EXISTS cached_messages_fts
                 USING fts5(chat_name, sender_name, text, content='cached_messages', content_rowid='id', tokenize='unicode61');
             CREATE TRIGGER IF NOT EXISTS cached_messages_ai AFTER INSERT ON cached_messages BEGIN
                 INSERT INTO cached_messages_fts(rowid, chat_name, sender_name, text)
                 VALUES (new.id, new.chat_name, COALESCE(new.sender_name, ''), new.text);
             END;
             CREATE TRIGGER IF NOT EXISTS cached_messages_ad AFTER DELETE ON cached_messages BEGIN
                 INSERT INTO cached_messages_fts(cached_messages_fts, rowid, chat_name, sender_name, text)
                 VALUES ('delete', old.id, old.chat_name, COALESCE(old.sender_name, ''), old.text);
             END;
             CREATE TRIGGER IF NOT EXISTS cached_messages_au AFTER UPDATE ON cached_messages BEGIN
                 INSERT INTO cached_messages_fts(cached_messages_fts, rowid, chat_name, sender_name, text)
                 VALUES ('delete', old.id, old.chat_name, COALESCE(old.sender_name, ''), old.text);
                 INSERT INTO cached_messages_fts(rowid, chat_name, sender_name, text)
                 VALUES (new.id, new.chat_name, COALESCE(new.sender_name, ''), new.text);
             END;",
        )?;
        // One-time FTS5 rebuild if existing messages haven't been indexed yet.
        // For external-content FTS5 tables, querying the FTS table directly reads the base table,
        // so query `_docsize` to get the actual indexed document count.
        let msg_count: i64 =
            conn.query_row("SELECT COUNT(*) FROM cached_messages", [], |r| r.get(0))?;
        if msg_count > 0 {
            let fts_count: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM cached_messages_fts_docsize",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            if fts_count == 0 {
                let _ = conn.execute(
                    "INSERT INTO cached_messages_fts(cached_messages_fts) VALUES('rebuild')",
                    [],
                );
            }
        }
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
            db_path,
        })
    }

    pub fn upsert_chats(&self, pid: i32, chats: &[ChatSession]) -> rusqlite::Result<()> {
        let mut conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn.transaction()?;
        let now = Utc::now().to_rfc3339();
        {
            let mut stmt = tx.prepare(
                "INSERT INTO cached_chats
                 (pid, name, unread, unread_count, muted, pinned, mentioned_me, has_draft, time, preview, is_active, sort_order, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
                 ON CONFLICT(pid, name) DO UPDATE SET
                     unread = excluded.unread,
                     unread_count = excluded.unread_count,
                     muted = excluded.muted,
                     pinned = excluded.pinned,
                     mentioned_me = excluded.mentioned_me,
                     has_draft = excluded.has_draft,
                     time = excluded.time,
                     preview = excluded.preview,
                     is_active = excluded.is_active,
                     sort_order = excluded.sort_order,
                     updated_at = excluded.updated_at",
            )?;
            for (idx, c) in chats.iter().enumerate() {
                stmt.execute(params![
                    pid,
                    c.name,
                    c.unread as i32,
                    c.unread_count.map(|v| v as i64),
                    c.muted as i32,
                    c.pinned as i32,
                    c.mentioned_me as i32,
                    c.has_draft as i32,
                    c.time,
                    c.preview,
                    c.is_active as i32,
                    idx as i64,
                    now,
                ])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    /// Upsert messages for a chat and return only the *newly inserted* messages (for live diff pushes).
    pub fn upsert_messages(
        &self,
        pid: i32,
        chat_name: &str,
        messages: &[ChatMessage],
    ) -> rusqlite::Result<Vec<ChatMessage>> {
        let mut conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn.transaction()?;
        let now = Utc::now().to_rfc3339();
        let mut newly_added = Vec::new();
        {
            let mut stmt = tx.prepare(
                "INSERT OR IGNORE INTO cached_messages
                 (pid, chat_name, dedup_key, sender, sender_name, text, msg_type, time, is_voice, voice_transcribed, voice_duration_sec, quoted_text, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
            )?;
            let mut batch_counts: std::collections::HashMap<String, usize> =
                std::collections::HashMap::new();
            for m in messages {
                let sender_str = match m.sender {
                    MessageSender::SelfUser => "SELF",
                    MessageSender::Other => "OTHER",
                    MessageSender::System => "SYSTEM",
                };
                let base_key = format!(
                    "{}|{}|{}|{}",
                    sender_str,
                    m.sender_name.as_deref().unwrap_or(""),
                    m.time.as_deref().unwrap_or(""),
                    m.text.trim()
                );
                let occ = batch_counts.entry(base_key.clone()).or_insert(0);
                *occ += 1;
                let dedup_key = if *occ == 1 {
                    base_key
                } else {
                    format!("{}#{}", base_key, *occ)
                };
                let changed = stmt.execute(params![
                    pid,
                    chat_name,
                    dedup_key,
                    sender_str,
                    m.sender_name,
                    m.text,
                    m.msg_type,
                    m.time,
                    m.is_voice.unwrap_or(false) as i32,
                    m.voice_transcribed.unwrap_or(false) as i32,
                    m.voice_duration_sec.map(|v| v as i64),
                    m.quoted_text,
                    now,
                ])?;
                if changed > 0 {
                    newly_added.push(m.clone());
                }
            }
        }
        tx.commit()?;
        Ok(newly_added)
    }

    /// Prune older cached messages so each `(pid, chat_name)` retains at most `max_per_chat` most recent messages.
    pub fn prune_old_messages(&self, max_per_chat: usize) -> rusqlite::Result<usize> {
        if max_per_chat == 0 {
            return Ok(0);
        }
        let mut conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn.transaction()?;
        let deleted = tx.execute(
            "DELETE FROM cached_messages
             WHERE id IN (
                 SELECT id FROM (
                     SELECT id, ROW_NUMBER() OVER (PARTITION BY pid, chat_name ORDER BY id DESC) AS rn
                     FROM cached_messages
                 )
                 WHERE rn > ?1
             )",
            params![max_per_chat as i64],
        )?;
        tx.commit()?;
        Ok(deleted)
    }

    pub fn get_chats(&self, pid: Option<i32>) -> rusqlite::Result<Vec<ChatSession>> {
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let mut out = Vec::new();
        if let Some(p) = pid {
            let mut stmt = conn.prepare(
                "SELECT name, unread, unread_count, muted, pinned, mentioned_me, has_draft, time, preview, is_active
                 FROM cached_chats WHERE pid = ?1 ORDER BY sort_order ASC, updated_at DESC",
            )?;
            let rows = stmt.query_map(params![p], map_chat_row)?;
            for r in rows {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT name, unread, unread_count, muted, pinned, mentioned_me, has_draft, time, preview, is_active
                 FROM cached_chats ORDER BY updated_at DESC, sort_order ASC LIMIT 200",
            )?;
            let rows = stmt.query_map([], map_chat_row)?;
            for r in rows {
                out.push(r?);
            }
        }
        Ok(out)
    }

    pub fn get_messages(
        &self,
        pid: Option<i32>,
        chat_name: &str,
        limit: usize,
        offset: usize,
    ) -> rusqlite::Result<Vec<ChatMessage>> {
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let mut rows_vec = Vec::new();
        if let Some(p) = pid {
            let mut stmt = conn.prepare(
                "SELECT sender, sender_name, text, msg_type, time, is_voice, voice_transcribed, voice_duration_sec, quoted_text
                 FROM cached_messages
                 WHERE pid = ?1 AND chat_name = ?2
                 ORDER BY id DESC
                 LIMIT ?3 OFFSET ?4",
            )?;
            let rows = stmt.query_map(
                params![p, chat_name, limit as i64, offset as i64],
                map_msg_row,
            )?;
            for r in rows {
                rows_vec.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT sender, sender_name, text, msg_type, time, is_voice, voice_transcribed, voice_duration_sec, quoted_text
                 FROM cached_messages
                 WHERE chat_name = ?1
                 ORDER BY id DESC
                 LIMIT ?2 OFFSET ?3",
            )?;
            let rows =
                stmt.query_map(params![chat_name, limit as i64, offset as i64], map_msg_row)?;
            for r in rows {
                rows_vec.push(r?);
            }
        }
        // Return in chronological order (oldest -> newest)
        rows_vec.reverse();
        Ok(rows_vec)
    }

    pub fn search_messages(
        &self,
        pid: Option<i32>,
        query: &str,
        limit: usize,
    ) -> rusqlite::Result<Vec<SearchHit>> {
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return Ok(Vec::new());
        }

        // Try FTS5 full-text search first (token-quoted prefix match)
        let fts_terms: Vec<String> = trimmed
            .split_whitespace()
            .filter(|t| !t.is_empty())
            .map(|t| format!("\"{}\"*", t.replace('"', "\"\"")))
            .collect();
        let mut out = Vec::new();
        if !fts_terms.is_empty() {
            let fts_query = fts_terms.join(" ");
            let fts_res = if let Some(p) = pid {
                conn.prepare(
                    "SELECT m.chat_name, m.sender, m.sender_name, m.text, m.time, m.msg_type
                     FROM cached_messages_fts f
                     JOIN cached_messages m ON m.id = f.rowid
                     WHERE m.pid = ?1 AND cached_messages_fts MATCH ?2
                     ORDER BY m.id DESC LIMIT ?3",
                )
                .and_then(|mut stmt| {
                    let rows =
                        stmt.query_map(params![p, fts_query, limit as i64], map_search_row)?;
                    rows.collect::<rusqlite::Result<Vec<_>>>()
                })
            } else {
                conn.prepare(
                    "SELECT m.chat_name, m.sender, m.sender_name, m.text, m.time, m.msg_type
                     FROM cached_messages_fts f
                     JOIN cached_messages m ON m.id = f.rowid
                     WHERE cached_messages_fts MATCH ?1
                     ORDER BY m.id DESC LIMIT ?2",
                )
                .and_then(|mut stmt| {
                    let rows = stmt.query_map(params![fts_query, limit as i64], map_search_row)?;
                    rows.collect::<rusqlite::Result<Vec<_>>>()
                })
            };
            if let Ok(hits) = fts_res
                && !hits.is_empty()
            {
                return Ok(hits);
            }
        }

        // Fallback to escaped LIKE search (handles CJK mid-word substrings & symbols)
        let escaped = trimmed
            .replace('\\', "\\\\")
            .replace('%', "\\%")
            .replace('_', "\\_");
        let pattern = format!("%{}%", escaped);
        if let Some(p) = pid {
            let mut stmt = conn.prepare(
                "SELECT chat_name, sender, sender_name, text, time, msg_type
                 FROM cached_messages
                 WHERE pid = ?1 AND (text LIKE ?2 ESCAPE '\\' OR chat_name LIKE ?2 ESCAPE '\\')
                 ORDER BY id DESC LIMIT ?3",
            )?;
            let rows = stmt.query_map(params![p, pattern, limit as i64], map_search_row)?;
            for r in rows {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT chat_name, sender, sender_name, text, time, msg_type
                 FROM cached_messages
                 WHERE text LIKE ?1 ESCAPE '\\' OR chat_name LIKE ?1 ESCAPE '\\'
                 ORDER BY id DESC LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![pattern, limit as i64], map_search_row)?;
            for r in rows {
                out.push(r?);
            }
        }
        Ok(out)
    }

    pub fn stats(&self) -> rusqlite::Result<CacheStats> {
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let total_chats: i64 =
            conn.query_row("SELECT COUNT(*) FROM cached_chats", [], |r| r.get(0))?;
        let total_messages: i64 =
            conn.query_row("SELECT COUNT(*) FROM cached_messages", [], |r| r.get(0))?;
        Ok(CacheStats {
            db_path: self.db_path.to_string_lossy().to_string(),
            total_chats: total_chats as usize,
            total_messages: total_messages as usize,
        })
    }
}

fn map_chat_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ChatSession> {
    Ok(ChatSession {
        name: row.get(0)?,
        unread: row.get::<_, i32>(1)? != 0,
        unread_count: row.get::<_, Option<i64>>(2)?.map(|v| v as u32),
        muted: row.get::<_, i32>(3)? != 0,
        pinned: row.get::<_, i32>(4)? != 0,
        mentioned_me: row.get::<_, i32>(5)? != 0,
        has_draft: row.get::<_, i32>(6)? != 0,
        time: row.get(7)?,
        preview: row.get(8)?,
        is_active: row.get::<_, i32>(9)? != 0,
    })
}

fn map_msg_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ChatMessage> {
    let sender_str: String = row.get(0)?;
    let sender = match sender_str.as_str() {
        "SELF" => MessageSender::SelfUser,
        "SYSTEM" => MessageSender::System,
        _ => MessageSender::Other,
    };
    Ok(ChatMessage {
        sender,
        sender_name: row.get(1)?,
        text: row.get(2)?,
        msg_type: row.get(3)?,
        time: row.get(4)?,
        is_voice: Some(row.get::<_, i32>(5)? != 0),
        voice_transcribed: Some(row.get::<_, i32>(6)? != 0),
        voice_duration_sec: row.get::<_, Option<i64>>(7)?.map(|v| v as u32),
        quoted_text: row.get(8)?,
        forwarded_messages: None,
    })
}

fn map_search_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SearchHit> {
    let sender: String = row.get(1)?;
    let sender_name: Option<String> = row.get(2)?;
    Ok(SearchHit {
        chat_name: row.get(0)?,
        sender: Some(sender_name.unwrap_or(sender)),
        text: row.get(3)?,
        time: row.get(4)?,
        category: row.get(5)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sqlite_cache_upsert_dedup_and_search() {
        let tmp =
            std::env::temp_dir().join(format!("wechat-cache-test-{}.db", uuid::Uuid::new_v4()));
        let cache = RelayCache::open(&tmp).unwrap();

        let chats = vec![ChatSession {
            name: "Emily".into(),
            unread: true,
            unread_count: Some(2),
            muted: false,
            pinned: true,
            mentioned_me: false,
            has_draft: false,
            time: Some("12:30".into()),
            preview: Some("Hello world".into()),
            is_active: true,
        }];
        cache.upsert_chats(720, &chats).unwrap();
        assert_eq!(cache.get_chats(Some(720)).unwrap().len(), 1);

        let msgs = vec![
            ChatMessage {
                sender: MessageSender::Other,
                sender_name: Some("Emily".into()),
                text: "Hello from sqlite cache".into(),
                msg_type: Some("text".into()),
                time: Some("12:30".into()),
                is_voice: Some(false),
                voice_transcribed: Some(false),
                voice_duration_sec: None,
                quoted_text: None,
                forwarded_messages: None,
            },
            ChatMessage {
                sender: MessageSender::SelfUser,
                sender_name: None,
                text: "Got it!".into(),
                msg_type: Some("text".into()),
                time: Some("12:31".into()),
                is_voice: Some(false),
                voice_transcribed: Some(false),
                voice_duration_sec: None,
                quoted_text: None,
                forwarded_messages: None,
            },
        ];
        let added1 = cache.upsert_messages(720, "Emily", &msgs).unwrap();
        assert_eq!(added1.len(), 2);
        // Second upsert of identical messages returns 0 newly added
        let added2 = cache.upsert_messages(720, "Emily", &msgs).unwrap();
        assert_eq!(added2.len(), 0);

        let fetched = cache.get_messages(Some(720), "Emily", 20, 0).unwrap();
        assert_eq!(fetched.len(), 2);
        assert_eq!(fetched[0].text, "Hello from sqlite cache");
        assert_eq!(fetched[1].text, "Got it!");

        let hits = cache.search_messages(Some(720), "sqlite", 10).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].chat_name, "Emily");

        let stats = cache.stats().unwrap();
        assert_eq!(stats.total_chats, 1);
        assert_eq!(stats.total_messages, 2);

        // Repeated identical messages in the same batch should both be preserved
        let repeated = vec![
            ChatMessage {
                sender: MessageSender::SelfUser,
                sender_name: None,
                text: "ok".into(),
                msg_type: Some("text".into()),
                time: Some("12:32".into()),
                is_voice: Some(false),
                voice_transcribed: Some(false),
                voice_duration_sec: None,
                quoted_text: None,
                forwarded_messages: None,
            },
            ChatMessage {
                sender: MessageSender::SelfUser,
                sender_name: None,
                text: "ok".into(),
                msg_type: Some("text".into()),
                time: Some("12:32".into()),
                is_voice: Some(false),
                voice_transcribed: Some(false),
                voice_duration_sec: None,
                quoted_text: None,
                forwarded_messages: None,
            },
        ];
        let added_rep = cache.upsert_messages(720, "Emily", &repeated).unwrap();
        assert_eq!(added_rep.len(), 2);
        // Re-upserting the same batch adds 0
        assert_eq!(
            cache
                .upsert_messages(720, "Emily", &repeated)
                .unwrap()
                .len(),
            0
        );

        // Prune to keep only 2 most recent messages per chat
        let pruned = cache.prune_old_messages(2).unwrap();
        assert_eq!(pruned, 2);
        assert_eq!(
            cache.get_messages(Some(720), "Emily", 20, 0).unwrap().len(),
            2
        );

        let _ = std::fs::remove_file(&tmp);
    }
}
