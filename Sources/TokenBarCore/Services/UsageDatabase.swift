import Foundation
import GRDB

public final class UsageDatabase: @unchecked Sendable {
    public let queue: DatabaseQueue

    public init(url: URL = UsageDatabase.defaultDatabaseURL()) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        queue = try DatabaseQueue(path: url.path)
        try UsageDatabase.migrator.migrate(queue)
    }

    public static func defaultDatabaseURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("TokenBar", isDirectory: true)
            .appendingPathComponent("tokenbar.sqlite")
    }

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("initial") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS usage_events (
                id TEXT PRIMARY KEY,
                agent TEXT NOT NULL,
                project_path TEXT,
                project_name TEXT NOT NULL,
                session_id TEXT NOT NULL,
                timestamp INTEGER NOT NULL,
                input_tokens INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL,
                cache_tokens INTEGER NOT NULL,
                reasoning_tokens INTEGER,
                source_path TEXT NOT NULL,
                parser TEXT NOT NULL,
                confidence REAL NOT NULL
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_events_ts ON usage_events(timestamp);")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_events_project ON usage_events(project_name, timestamp);")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_events_agent ON usage_events(agent, timestamp);")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_events_session ON usage_events(session_id);")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS prompts (
                id TEXT PRIMARY KEY,
                event_id TEXT,
                agent TEXT NOT NULL,
                project_name TEXT NOT NULL,
                session_id TEXT NOT NULL,
                timestamp INTEGER NOT NULL,
                content TEXT NOT NULL,
                content_hash TEXT NOT NULL,
                source_path TEXT NOT NULL,
                FOREIGN KEY (event_id) REFERENCES usage_events(id)
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_prompts_session ON prompts(session_id, timestamp);")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_prompts_project ON prompts(project_name, timestamp);")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS source_watermarks (
                source_path TEXT PRIMARY KEY,
                agent TEXT NOT NULL,
                last_mtime INTEGER NOT NULL,
                last_byte_offset INTEGER NOT NULL,
                last_event_id TEXT,
                updated_at INTEGER NOT NULL
            );
            """)

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS checkpoints (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                started_at INTEGER NOT NULL,
                ended_at INTEGER,
                trigger TEXT NOT NULL,
                events_added INTEGER NOT NULL DEFAULT 0,
                prompts_added INTEGER NOT NULL DEFAULT 0,
                warnings INTEGER NOT NULL DEFAULT 0,
                error TEXT
            );
            """)

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS source_warnings (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                checkpoint_id INTEGER,
                source_name TEXT NOT NULL,
                source_path TEXT NOT NULL,
                line_number INTEGER,
                message TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                FOREIGN KEY (checkpoint_id) REFERENCES checkpoints(id)
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_source_warnings_checkpoint ON source_warnings(checkpoint_id);")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS custom_sources (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                engine TEXT NOT NULL DEFAULT 'claudeCode',
                directory TEXT NOT NULL,
                glob_pattern TEXT NOT NULL,
                format TEXT NOT NULL,
                display_agent TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                field_mapping TEXT NOT NULL DEFAULT '{"inputTokens":"usage.input_tokens","outputTokens":"usage.output_tokens","cacheReadTokens":"usage.cache_read_input_tokens","cacheCreationTokens":"usage.cache_creation_input_tokens","model":"model"}',
                created_at INTEGER NOT NULL
            );
            """)
        }
        migrator.registerMigration("v2_add_inode_to_watermarks") { db in
            let columns = try db.columns(in: "source_watermarks")
            if !columns.contains(where: { $0.name == "last_inode" }) {
                try db.alter(table: "source_watermarks") { table in
                    table.add(column: "last_inode", .integer)
                }
            }
        }
        migrator.registerMigration("v3_ensure_source_warnings_table") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS source_warnings (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                checkpoint_id INTEGER,
                source_name TEXT NOT NULL,
                source_path TEXT NOT NULL,
                line_number INTEGER,
                message TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                FOREIGN KEY (checkpoint_id) REFERENCES checkpoints(id)
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_source_warnings_checkpoint ON source_warnings(checkpoint_id);")
        }
        migrator.registerMigration("v4_add_model_name_to_usage_events") { db in
            let columns = try db.columns(in: "usage_events")
            if !columns.contains(where: { $0.name == "model_name" }) {
                try db.alter(table: "usage_events") { table in
                    table.add(column: "model_name", .text)
                }
                try db.execute(sql: "DELETE FROM source_watermarks")
            }
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_events_model_name ON usage_events(model_name);")
        }
        migrator.registerMigration("v5_add_custom_source_field_mapping") { db in
            let columns = try db.columns(in: "custom_sources")
            if !columns.contains(where: { $0.name == "field_mapping" }) {
                try db.alter(table: "custom_sources") { table in
                    table.add(column: "field_mapping", .text)
                }
                try db.execute(sql: """
                UPDATE custom_sources
                SET field_mapping = '{"inputTokens":"usage.input_tokens","outputTokens":"usage.output_tokens","cacheReadTokens":"usage.cache_read_input_tokens","cacheCreationTokens":"usage.cache_creation_input_tokens","model":"model"}'
                WHERE field_mapping IS NULL OR LENGTH(TRIM(field_mapping)) = 0
                """)
            }
        }
        migrator.registerMigration("v6_add_custom_source_engine") { db in
            let columns = try db.columns(in: "custom_sources")
            if !columns.contains(where: { $0.name == "engine" }) {
                try db.alter(table: "custom_sources") { table in
                    table.add(column: "engine", .text)
                }
                try db.execute(sql: """
                UPDATE custom_sources
                SET engine = CASE
                    WHEN format = 'codex_jsonl' THEN 'codex'
                    WHEN format = 'claude_code_jsonl' THEN 'claudeCode'
                    ELSE 'claudeCode'
                END
                WHERE engine IS NULL OR LENGTH(TRIM(engine)) = 0
                """)
            }
        }
        migrator.registerMigration("v7_deduplicate_custom_sources_by_path") { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, directory, glob_pattern
                FROM custom_sources
                ORDER BY created_at ASC, name ASC
                """
            )
            var seenKeys = Set<String>()
            for row in rows {
                let id: String = row["id"]
                let directory: String = row["directory"]
                let globPattern: String = row["glob_pattern"]
                let key = CustomSourceRecord.sourcePathKey(directory: directory, globPattern: globPattern)
                if seenKeys.contains(key) {
                    try db.execute(sql: "DELETE FROM custom_sources WHERE id = ?", arguments: [id])
                } else {
                    seenKeys.insert(key)
                }
            }
        }
        migrator.registerMigration("v8_add_range_rollup_index") { db in
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_events_range_covering
            ON usage_events(timestamp, project_name, agent, model_name, input_tokens, output_tokens, cache_tokens)
            """)
        }
        migrator.registerMigration("v9_add_saved_prompts") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS saved_prompts (
                id TEXT PRIMARY KEY,
                slug TEXT UNIQUE NOT NULL,
                title TEXT NOT NULL,
                body TEXT NOT NULL,
                source_prompt_id TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_saved_prompts_updated ON saved_prompts(updated_at DESC);")
        }
        migrator.registerMigration("v10_add_prompts_fts") { db in
            // FTS5 full-text search index. Previously prompt search ran
            // `LOWER(content) LIKE '%x%'` which is a per-keystroke full
            // table scan (~10MB of UTF-8 walked on 5k-prompt projects).
            try db.execute(sql: """
            CREATE VIRTUAL TABLE IF NOT EXISTS prompts_fts USING fts5(
                content,
                content='prompts',
                content_rowid='rowid',
                tokenize='porter unicode61'
            );
            """)
            try db.execute(sql: """
            INSERT INTO prompts_fts(rowid, content)
            SELECT rowid, content FROM prompts;
            """)
            try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS prompts_fts_ai AFTER INSERT ON prompts BEGIN
                INSERT INTO prompts_fts(rowid, content) VALUES (new.rowid, new.content);
            END;
            """)
            try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS prompts_fts_ad AFTER DELETE ON prompts BEGIN
                INSERT INTO prompts_fts(prompts_fts, rowid, content) VALUES ('delete', old.rowid, old.content);
            END;
            """)
            try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS prompts_fts_au AFTER UPDATE ON prompts BEGIN
                INSERT INTO prompts_fts(prompts_fts, rowid, content) VALUES ('delete', old.rowid, old.content);
                INSERT INTO prompts_fts(rowid, content) VALUES (new.rowid, new.content);
            END;
            """)
        }
        migrator.registerMigration("v11_saved_prompt_frontmatter_fields") { db in
            // Variables-First Editor (prompt-editor-v2): expose argument-hint
            // and allowed-tools as first-class fields. NULL hint means the
            // frontmatter key is omitted; allowed_tools is a comma-separated
            // ASCII list (empty string means "no key written").
            try db.execute(sql: "ALTER TABLE saved_prompts ADD COLUMN argument_hint TEXT;")
            try db.execute(sql: "ALTER TABLE saved_prompts ADD COLUMN allowed_tools TEXT;")
        }
        migrator.registerMigration("v12_split_cache_tokens") { db in
            try db.execute(sql: "ALTER TABLE usage_events ADD COLUMN cache_read_tokens INTEGER NOT NULL DEFAULT 0;")
            try db.execute(sql: "ALTER TABLE usage_events ADD COLUMN cache_creation_tokens INTEGER NOT NULL DEFAULT 0;")
            try db.execute(sql: "UPDATE usage_events SET cache_read_tokens = cache_tokens, cache_creation_tokens = 0;")
            try db.execute(sql: "DELETE FROM source_watermarks;")
        }
        migrator.registerMigration("v13_add_plugin_fields") { db in
            let columns = try db.columns(in: "custom_sources")
            if !columns.contains(where: { $0.name == "plugin_id" }) {
                try db.execute(sql: "ALTER TABLE custom_sources ADD COLUMN plugin_id TEXT;")
                try db.execute(sql: "ALTER TABLE custom_sources ADD COLUMN plugin_version TEXT;")
                try db.execute(sql: "ALTER TABLE custom_sources ADD COLUMN input_includes_cached INTEGER NOT NULL DEFAULT 0;")
                try db.execute(sql: "ALTER TABLE custom_sources ADD COLUMN timestamp_format TEXT NOT NULL DEFAULT 'iso8601';")
                try db.execute(sql: "ALTER TABLE custom_sources ADD COLUMN sqlite_query TEXT;")
                try db.execute(sql: "ALTER TABLE custom_sources ADD COLUMN executable_config TEXT;")
            }
        }
        migrator.registerMigration("v14_add_library_tables") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS library_skills (
                path TEXT PRIMARY KEY,
                scope TEXT NOT NULL,
                scope_root TEXT NOT NULL,
                name TEXT NOT NULL,
                is_symlink INTEGER NOT NULL DEFAULT 0,
                resolved_target TEXT,
                is_broken INTEGER NOT NULL DEFAULT 0,
                size_bytes INTEGER NOT NULL DEFAULT 0,
                estimated_tokens INTEGER NOT NULL DEFAULT 0,
                description TEXT,
                allowed_tools TEXT,
                plugin_id TEXT,
                modified_at REAL NOT NULL,
                scanned_at REAL NOT NULL
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_library_skills_scope ON library_skills(scope);")
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS library_mcp (
                scope TEXT NOT NULL,
                source_file TEXT NOT NULL,
                name TEXT NOT NULL,
                command TEXT NOT NULL,
                args TEXT,
                env_keys TEXT,
                estimated_tokens INTEGER NOT NULL DEFAULT 0,
                scanned_at REAL NOT NULL,
                PRIMARY KEY (scope, source_file, name)
            );
            """)
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS library_scan_state (
                scope TEXT PRIMARY KEY,
                last_scan_at REAL NOT NULL,
                last_error TEXT,
                skill_count INTEGER NOT NULL DEFAULT 0,
                mcp_count INTEGER NOT NULL DEFAULT 0
            );
            """)
        }
        migrator.registerMigration("v15_library_skills_path_pk_plugin_id") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS library_skills;")
            try db.execute(sql: """
            CREATE TABLE library_skills (
                path TEXT PRIMARY KEY,
                scope TEXT NOT NULL,
                scope_root TEXT NOT NULL,
                name TEXT NOT NULL,
                is_symlink INTEGER NOT NULL DEFAULT 0,
                resolved_target TEXT,
                is_broken INTEGER NOT NULL DEFAULT 0,
                size_bytes INTEGER NOT NULL DEFAULT 0,
                estimated_tokens INTEGER NOT NULL DEFAULT 0,
                description TEXT,
                allowed_tools TEXT,
                plugin_id TEXT,
                modified_at REAL NOT NULL,
                scanned_at REAL NOT NULL
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_library_skills_scope ON library_skills(scope);")
            try db.execute(sql: "DROP TABLE IF EXISTS library_mcp;")
            try db.execute(sql: """
            CREATE TABLE library_mcp (
                scope TEXT NOT NULL,
                source_file TEXT NOT NULL,
                name TEXT NOT NULL,
                command TEXT NOT NULL,
                args TEXT,
                env_keys TEXT,
                estimated_tokens INTEGER NOT NULL DEFAULT 0,
                scanned_at REAL NOT NULL,
                PRIMARY KEY (scope, source_file, name)
            );
            """)
        }
        migrator.registerMigration("v16_add_library_plugins") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS library_plugins (
                full_id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                marketplace TEXT NOT NULL,
                version TEXT NOT NULL,
                scope TEXT NOT NULL,
                install_path TEXT NOT NULL,
                project_path TEXT,
                installed_at REAL
            );
            """)
        }
        migrator.registerMigration("v17_library_mcp_disabled_project_root") { db in
            let columns = try db.columns(in: "library_mcp")
            if !columns.contains(where: { $0.name == "is_disabled" }) {
                try db.execute(sql: "ALTER TABLE library_mcp ADD COLUMN is_disabled INTEGER NOT NULL DEFAULT 0;")
            }
            if !columns.contains(where: { $0.name == "project_root" }) {
                try db.execute(sql: "ALTER TABLE library_mcp ADD COLUMN project_root TEXT;")
            }
        }
        migrator.registerMigration("v18_rename_custom_sources_engine_to_plugin") { db in
            let columns = try db.columns(in: "custom_sources")
            let hasEngine = columns.contains(where: { $0.name == "engine" })
            let hasPlugin = columns.contains(where: { $0.name == "plugin" })
            if hasEngine && !hasPlugin {
                try db.execute(sql: "ALTER TABLE custom_sources RENAME COLUMN engine TO plugin;")
            }
        }
        migrator.registerMigration("v19_normalize_codex_cached_input") { db in
            try db.execute(sql: """
            UPDATE usage_events
            SET input_tokens = MAX(input_tokens - cache_read_tokens - cache_creation_tokens, 0)
            WHERE agent = 'codex'
            """)
        }
        migrator.registerMigration("v20_add_actual_cost_and_cursor_sync") { db in
            let eventColumns = try db.columns(in: "usage_events")
            if !eventColumns.contains(where: { $0.name == "actual_cost_usd" }) {
                try db.execute(sql: "ALTER TABLE usage_events ADD COLUMN actual_cost_usd REAL;")
            }
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS remote_source_snapshots (
                source_id TEXT PRIMARY KEY,
                last_success_at INTEGER,
                coverage_start INTEGER,
                coverage_end INTEGER,
                total_events INTEGER NOT NULL DEFAULT 0 CHECK(total_events >= 0),
                token_events INTEGER NOT NULL DEFAULT 0 CHECK(token_events >= 0),
                attributed_events INTEGER NOT NULL DEFAULT 0 CHECK(attributed_events >= 0),
                cost_events INTEGER NOT NULL DEFAULT 0 CHECK(cost_events >= 0),
                last_error TEXT
            );
            """)
            try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS idx_events_source_timestamp
            ON usage_events(source_path, timestamp)
            """)
        }
        migrator.registerMigration("v21_add_generation_timing") { db in
            let eventColumns = try db.columns(in: "usage_events")
            if !eventColumns.contains(where: { $0.name == "generation_start_ms" }) {
                try db.execute(sql: "ALTER TABLE usage_events ADD COLUMN generation_start_ms INTEGER;")
            }
            if !eventColumns.contains(where: { $0.name == "generation_end_ms" }) {
                try db.execute(sql: "ALTER TABLE usage_events ADD COLUMN generation_end_ms INTEGER;")
            }
        }
        migrator.registerMigration("v22_replay_devin_transcripts") { db in
            // Replay files still on disk through authoritative path replacement.
            // Devin rotates transcripts, so keep events for paths that are gone.
            try db.execute(
                sql: "DELETE FROM source_watermarks WHERE agent = ?",
                arguments: [AgentKind.devin.rawValue]
            )
        }
        migrator.registerMigration("v23_backfill_generation_timing") { db in
            // Re-read supported sources to fill timing on existing events.
            // The event IDs and historical token counts remain in place.
            try db.execute(sql: "DELETE FROM source_watermarks WHERE agent IN ('devin', 'kimi', 'openclaw')")
        }
        return migrator
    }
}

extension Date {
    var tokenBarMillisecondsSince1970: Int64 {
        Int64((timeIntervalSince1970 * 1_000).rounded())
    }

    /// A watermark stored by rounding up lands ahead of the real file mtime,
    /// which makes `JSONLIncrementalReader.decide` report "mtime regress" on
    /// every checkpoint. Floor instead so the stored value never leads the
    /// filesystem value. Event timestamps keep `.rounded()` above; truncating
    /// them can underflow integer-ms inputs reconstructed through Double.
    var tokenBarMillisecondsSince1970Floor: Int64 {
        Int64((timeIntervalSince1970 * 1_000).rounded(.down))
    }

    static func tokenBarDate(millisecondsSince1970 value: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(value) / 1_000)
    }
}
