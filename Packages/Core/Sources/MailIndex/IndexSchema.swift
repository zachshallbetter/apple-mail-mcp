import GRDB

/// Schema of the project index. Migrations are append-only: a change adds a new registered version.
enum IndexSchema {
    static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE accounts (
                        id TEXT PRIMARY KEY NOT NULL,
                        name TEXT NOT NULL,
                        kind TEXT NOT NULL
                    ) STRICT;

                    CREATE TABLE mailboxes (
                        id TEXT PRIMARY KEY NOT NULL,
                        account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                        url TEXT NOT NULL,
                        path TEXT NOT NULL,
                        role TEXT
                    ) STRICT;
                    CREATE INDEX mailboxes_account ON mailboxes(account_id);

                    CREATE TABLE messages (
                        rid INTEGER PRIMARY KEY,
                        id TEXT NOT NULL UNIQUE,
                        account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                        thread_id TEXT,
                        message_id_header TEXT,
                        subject TEXT NOT NULL,
                        from_text TEXT NOT NULL,
                        to_text TEXT NOT NULL,
                        cc_text TEXT NOT NULL,
                        addresses_text TEXT NOT NULL,
                        body_text TEXT NOT NULL,
                        attachment_names TEXT NOT NULL,
                        snippet TEXT NOT NULL,
                        date_received INTEGER NOT NULL,
                        date_sent INTEGER,
                        size INTEGER NOT NULL,
                        read INTEGER NOT NULL,
                        flagged INTEGER NOT NULL,
                        flag_color INTEGER,
                        junk INTEGER NOT NULL,
                        has_attachments INTEGER NOT NULL,
                        partial_content INTEGER NOT NULL
                    ) STRICT;
                    CREATE INDEX messages_date ON messages(date_received, rid);
                    CREATE INDEX messages_account_date ON messages(account_id, date_received, rid);
                    CREATE INDEX messages_thread ON messages(thread_id, date_received, rid);

                    CREATE TABLE addresses (
                        message_rid INTEGER NOT NULL REFERENCES messages(rid) ON DELETE CASCADE,
                        kind TEXT NOT NULL,
                        position INTEGER NOT NULL,
                        name TEXT,
                        email TEXT NOT NULL,
                        PRIMARY KEY (message_rid, kind, position)
                    ) STRICT, WITHOUT ROWID;

                    CREATE TABLE message_mailboxes (
                        message_rid INTEGER NOT NULL REFERENCES messages(rid) ON DELETE CASCADE,
                        mailbox_id TEXT NOT NULL REFERENCES mailboxes(id) ON DELETE CASCADE,
                        source_rowid INTEGER NOT NULL,
                        PRIMARY KEY (message_rid, mailbox_id)
                    ) STRICT, WITHOUT ROWID;
                    CREATE INDEX message_mailboxes_mailbox ON message_mailboxes(mailbox_id, message_rid);

                    CREATE TABLE attachments (
                        message_rid INTEGER NOT NULL REFERENCES messages(rid) ON DELETE CASCADE,
                        idx INTEGER NOT NULL,
                        filename TEXT,
                        mime_type TEXT NOT NULL,
                        size INTEGER,
                        PRIMARY KEY (message_rid, idx)
                    ) STRICT, WITHOUT ROWID;

                    CREATE TABLE quarantine (
                        source_key TEXT PRIMARY KEY NOT NULL,
                        mailbox_url TEXT NOT NULL,
                        source_rowid INTEGER NOT NULL,
                        reason TEXT NOT NULL,
                        detail TEXT NOT NULL,
                        attempts INTEGER NOT NULL,
                        first_failed_at INTEGER NOT NULL,
                        last_failed_at INTEGER NOT NULL,
                        next_retry_at INTEGER NOT NULL
                    ) STRICT;

                    CREATE TABLE sync_state (
                        key TEXT PRIMARY KEY NOT NULL,
                        value TEXT NOT NULL
                    ) STRICT;

                    -- Words: unicode61 with diacritics folded. External content: text lives only in messages.
                    CREATE VIRTUAL TABLE message_fts USING fts5(
                        subject, addresses_text, body_text, attachment_names,
                        content='messages', content_rowid='rid',
                        tokenize='unicode61 remove_diacritics 2'
                    );

                    -- Substrings of the subject and address fields (3 characters or more).
                    CREATE VIRTUAL TABLE message_trigram USING fts5(
                        subject, from_text, to_text, cc_text,
                        content='messages', content_rowid='rid',
                        tokenize='trigram'
                    );

                    CREATE TRIGGER messages_ai AFTER INSERT ON messages BEGIN
                        INSERT INTO message_fts(rowid, subject, addresses_text, body_text, attachment_names)
                            VALUES (new.rid, new.subject, new.addresses_text, new.body_text, new.attachment_names);
                        INSERT INTO message_trigram(rowid, subject, from_text, to_text, cc_text)
                            VALUES (new.rid, new.subject, new.from_text, new.to_text, new.cc_text);
                    END;

                    CREATE TRIGGER messages_ad AFTER DELETE ON messages BEGIN
                        INSERT INTO message_fts(message_fts, rowid, subject, addresses_text, body_text, attachment_names)
                            VALUES ('delete', old.rid, old.subject, old.addresses_text, old.body_text, old.attachment_names);
                        INSERT INTO message_trigram(message_trigram, rowid, subject, from_text, to_text, cc_text)
                            VALUES ('delete', old.rid, old.subject, old.from_text, old.to_text, old.cc_text);
                    END;

                    CREATE TRIGGER messages_au AFTER UPDATE ON messages BEGIN
                        INSERT INTO message_fts(message_fts, rowid, subject, addresses_text, body_text, attachment_names)
                            VALUES ('delete', old.rid, old.subject, old.addresses_text, old.body_text, old.attachment_names);
                        INSERT INTO message_trigram(message_trigram, rowid, subject, from_text, to_text, cc_text)
                            VALUES ('delete', old.rid, old.subject, old.from_text, old.to_text, old.cc_text);
                        INSERT INTO message_fts(rowid, subject, addresses_text, body_text, attachment_names)
                            VALUES (new.rid, new.subject, new.addresses_text, new.body_text, new.attachment_names);
                        INSERT INTO message_trigram(rowid, subject, from_text, to_text, cc_text)
                            VALUES (new.rid, new.subject, new.from_text, new.to_text, new.cc_text);
                    END;
                    """)
        }
        migrator.registerMigration("v2") { db in
            // One vector per message: Float32 values, unit length (cosine similarity is a dot product). `model`
            // names the embedding model and revision; dimension 0 with an empty blob records "no vector can be
            // made for this text", so the message is not retried.
            try db.execute(
                sql: """
                    CREATE TABLE message_vectors (
                        rid INTEGER PRIMARY KEY NOT NULL REFERENCES messages(rid) ON DELETE CASCADE,
                        model TEXT NOT NULL,
                        dimension INTEGER NOT NULL,
                        vector BLOB NOT NULL
                    ) STRICT;
                    CREATE INDEX message_vectors_model ON message_vectors(model);
                    """)
        }
        migrator.registerMigration("v3") { db in
            // Decision 0019. Expand only: new message fields, and a change log kept by triggers so no write path
            // can skip it. `change_seq` is a counter, not a clock, so cursors are deterministic.
            try db.execute(
                sql: """
                    -- The full-text triggers re-index only when indexed text changes, so stamping change_seq
                    -- (and flag updates) never touches the FTS tables.
                    DROP TRIGGER messages_au;
                    CREATE TRIGGER messages_au AFTER UPDATE OF
                        subject, addresses_text, body_text, attachment_names, from_text, to_text, cc_text
                    ON messages BEGIN
                        INSERT INTO message_fts(message_fts, rowid, subject, addresses_text, body_text, attachment_names)
                            VALUES ('delete', old.rid, old.subject, old.addresses_text, old.body_text, old.attachment_names);
                        INSERT INTO message_trigram(message_trigram, rowid, subject, from_text, to_text, cc_text)
                            VALUES ('delete', old.rid, old.subject, old.from_text, old.to_text, old.cc_text);
                        INSERT INTO message_fts(rowid, subject, addresses_text, body_text, attachment_names)
                            VALUES (new.rid, new.subject, new.addresses_text, new.body_text, new.attachment_names);
                        INSERT INTO message_trigram(rowid, subject, from_text, to_text, cc_text)
                            VALUES (new.rid, new.subject, new.from_text, new.to_text, new.cc_text);
                    END;

                    ALTER TABLE messages ADD COLUMN list_id TEXT;
                    ALTER TABLE messages ADD COLUMN unsubscribe TEXT NOT NULL DEFAULT 'none';
                    ALTER TABLE messages ADD COLUMN replied INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE messages ADD COLUMN forwarded INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE messages ADD COLUMN urgent INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE messages ADD COLUMN change_seq INTEGER NOT NULL DEFAULT 0;
                    CREATE INDEX messages_change ON messages(change_seq);
                    CREATE INDEX messages_list ON messages(list_id) WHERE list_id IS NOT NULL;

                    CREATE TABLE change_counter (
                        one INTEGER PRIMARY KEY NOT NULL CHECK (one = 1),
                        seq INTEGER NOT NULL
                    ) STRICT;
                    INSERT INTO change_counter(one, seq) VALUES (1, 0);

                    -- A removed message: its ID, its account (for the allowlist) and the sequence it left at.
                    -- removed_at (the store's clock, through index_now()) only decides pruning; cursors never
                    -- depend on it.
                    CREATE TABLE removals (
                        id TEXT PRIMARY KEY NOT NULL,
                        account_id TEXT NOT NULL,
                        seq INTEGER NOT NULL,
                        removed_at INTEGER NOT NULL
                    ) STRICT;
                    CREATE INDEX removals_seq ON removals(seq);

                    CREATE TRIGGER messages_change_insert AFTER INSERT ON messages BEGIN
                        UPDATE change_counter SET seq = seq + 1;
                        UPDATE messages SET change_seq = (SELECT seq FROM change_counter) WHERE rid = NEW.rid;
                        DELETE FROM removals WHERE id = NEW.id;
                    END;
                    CREATE TRIGGER messages_change_update AFTER UPDATE OF
                    account_id, thread_id, message_id_header, subject, from_text, to_text, cc_text, body_text,
                    attachment_names, date_received, date_sent, size, read, flagged, flag_color, junk, has_attachments,
                    partial_content, list_id, unsubscribe, replied, forwarded, urgent
                    ON messages WHEN
                    NEW.account_id IS NOT OLD.account_id OR NEW.thread_id IS NOT OLD.thread_id OR NEW.message_id_header
                    IS NOT OLD.message_id_header OR NEW.subject IS NOT OLD.subject OR NEW.from_text IS NOT OLD.from_text
                    OR NEW.to_text IS NOT OLD.to_text OR NEW.cc_text IS NOT OLD.cc_text OR NEW.body_text IS NOT
                    OLD.body_text OR NEW.attachment_names IS NOT OLD.attachment_names OR NEW.date_received IS NOT
                    OLD.date_received OR NEW.date_sent IS NOT OLD.date_sent OR NEW.size IS NOT OLD.size OR NEW.read IS
                    NOT OLD.read OR NEW.flagged IS NOT OLD.flagged OR NEW.flag_color IS NOT OLD.flag_color OR NEW.junk
                    IS NOT OLD.junk OR NEW.has_attachments IS NOT OLD.has_attachments OR NEW.partial_content IS NOT
                    OLD.partial_content OR NEW.list_id IS NOT OLD.list_id OR NEW.unsubscribe IS NOT OLD.unsubscribe OR
                    NEW.replied IS NOT OLD.replied OR NEW.forwarded IS NOT OLD.forwarded OR NEW.urgent IS NOT OLD.urgent
                    BEGIN
                        UPDATE change_counter SET seq = seq + 1;
                        UPDATE messages SET change_seq = (SELECT seq FROM change_counter) WHERE rid = NEW.rid;
                    END;
                    CREATE TRIGGER messages_change_delete AFTER DELETE ON messages BEGIN
                        UPDATE change_counter SET seq = seq + 1;
                        INSERT INTO removals(id, account_id, seq, removed_at)
                            VALUES (OLD.id, OLD.account_id, (SELECT seq FROM change_counter), index_now())
                            ON CONFLICT(id) DO UPDATE SET seq = excluded.seq, removed_at = excluded.removed_at;
                    END;
                    -- Moving a message between mailboxes changes it too.
                    CREATE TRIGGER message_mailboxes_change_insert AFTER INSERT ON message_mailboxes BEGIN
                        UPDATE change_counter SET seq = seq + 1;
                        UPDATE messages SET change_seq = (SELECT seq FROM change_counter) WHERE rid = NEW.message_rid;
                    END;
                    CREATE TRIGGER message_mailboxes_change_delete AFTER DELETE ON message_mailboxes BEGIN
                        UPDATE change_counter SET seq = seq + 1;
                        UPDATE messages SET change_seq = (SELECT seq FROM change_counter) WHERE rid = OLD.message_rid;
                    END;
                    """)
            // A cursor names the index it came from; a rebuilt index has a new epoch, so old cursors expire.
            var generator = SystemRandomNumberGenerator()
            try db.execute(
                sql: "INSERT INTO sync_state(key, value) VALUES ('change_epoch', ?) ON CONFLICT(key) DO NOTHING",
                arguments: [String(format: "%016llx", generator.next() as UInt64)])
            try db.execute(
                sql: "INSERT INTO sync_state(key, value) VALUES ('removals_floor', '0') ON CONFLICT(key) DO NOTHING")
            // Existing rows lack the new fields: start the source over so the next sync reads every message again.
            // Unchanged text keeps its vector, so this doesn't re-embed the mailbox.
            try db.execute(sql: "DELETE FROM sync_state WHERE key = 'source_high_water_rowid'")
        }
        migrator.registerMigration("v4") { db in
            // Decision 0024. Expand only: Mail's category and important mark. Existing rows start with none; the sync
            // engine's rolling flag pass fills them in without re-reading message files.
            try db.execute(
                sql: """
                    ALTER TABLE messages ADD COLUMN category TEXT CHECK (category IN
                        ('primary', 'transactions', 'updates', 'promotions', 'unrecognized'));
                    ALTER TABLE messages ADD COLUMN mail_important INTEGER NOT NULL DEFAULT 0;
                    CREATE INDEX messages_category ON messages(category, date_received) WHERE category IS NOT NULL;

                    DROP TRIGGER messages_change_update;
                    CREATE TRIGGER messages_change_update AFTER UPDATE OF
                    account_id, thread_id, message_id_header, subject, from_text, to_text, cc_text, body_text,
                    attachment_names, date_received, date_sent, size, read, flagged, flag_color, junk, has_attachments,
                    partial_content, list_id, unsubscribe, replied, forwarded, urgent, category, mail_important
                    ON messages WHEN
                    NEW.account_id IS NOT OLD.account_id OR NEW.thread_id IS NOT OLD.thread_id OR NEW.message_id_header
                    IS NOT OLD.message_id_header OR NEW.subject IS NOT OLD.subject OR NEW.from_text IS NOT OLD.from_text
                    OR NEW.to_text IS NOT OLD.to_text OR NEW.cc_text IS NOT OLD.cc_text OR NEW.body_text IS NOT
                    OLD.body_text OR NEW.attachment_names IS NOT OLD.attachment_names OR NEW.date_received IS NOT
                    OLD.date_received OR NEW.date_sent IS NOT OLD.date_sent OR NEW.size IS NOT OLD.size OR NEW.read IS
                    NOT OLD.read OR NEW.flagged IS NOT OLD.flagged OR NEW.flag_color IS NOT OLD.flag_color OR NEW.junk
                    IS NOT OLD.junk OR NEW.has_attachments IS NOT OLD.has_attachments OR NEW.partial_content IS NOT
                    OLD.partial_content OR NEW.list_id IS NOT OLD.list_id OR NEW.unsubscribe IS NOT OLD.unsubscribe OR
                    NEW.replied IS NOT OLD.replied OR NEW.forwarded IS NOT OLD.forwarded OR NEW.urgent IS NOT OLD.urgent
                    OR NEW.category IS NOT OLD.category OR NEW.mail_important IS NOT OLD.mail_important
                    BEGIN
                        UPDATE change_counter SET seq = seq + 1;
                        UPDATE messages SET change_seq = (SELECT seq FROM change_counter) WHERE rid = NEW.rid;
                    END;
                    """)
        }
        migrator.registerMigration("v5") { db in
            // Decision 0025. Expand only: the invite a message carries and its attendees. Rows are filled at ingest,
            // so the source starts over once to read every message (and its Attachments folder) again; unchanged
            // text keeps its vector.
            try db.execute(
                sql: """
                    CREATE TABLE invites (
                        message_rid INTEGER PRIMARY KEY NOT NULL REFERENCES messages(rid) ON DELETE CASCADE,
                        uid TEXT NOT NULL,
                        method TEXT NOT NULL CHECK (method IN
                            ('request', 'cancel', 'reply', 'publish', 'counter', 'other')),
                        sequence INTEGER NOT NULL,
                        summary TEXT NOT NULL,
                        location TEXT,
                        starts_at INTEGER,
                        ends_at INTEGER,
                        all_day INTEGER NOT NULL,
                        time_zone TEXT,
                        time_unresolved INTEGER NOT NULL,
                        start_text TEXT,
                        recurring INTEGER NOT NULL,
                        cancelled INTEGER NOT NULL,
                        organizer_email TEXT,
                        organizer_name TEXT,
                        raw TEXT NOT NULL
                    ) STRICT;
                    CREATE INDEX invites_uid ON invites(uid, sequence);
                    CREATE INDEX invites_start ON invites(starts_at);

                    CREATE TABLE invite_attendees (
                        message_rid INTEGER NOT NULL REFERENCES invites(message_rid) ON DELETE CASCADE,
                        position INTEGER NOT NULL,
                        email TEXT NOT NULL,
                        name TEXT,
                        status TEXT NOT NULL CHECK (status IN
                            ('needs_action', 'accepted', 'declined', 'tentative', 'delegated', 'other')),
                        rsvp INTEGER NOT NULL,
                        PRIMARY KEY (message_rid, position)
                    ) STRICT, WITHOUT ROWID;
                    CREATE INDEX invite_attendees_email ON invite_attendees(email);
                    """)
            try db.execute(sql: "DELETE FROM sync_state WHERE key = 'source_high_water_rowid'")
        }
        return migrator
    }
}
