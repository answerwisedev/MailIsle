CREATE TABLE IF NOT EXISTS app_owner (
    id VARCHAR(36) PRIMARY KEY,
    singleton_slot INTEGER UNIQUE,
    username VARCHAR(100) NOT NULL UNIQUE,
    password_hash VARCHAR(100) NOT NULL,
    created_at BIGINT NOT NULL,
    password_set BOOLEAN,
    recovery_hash VARCHAR(64)
);
CREATE TABLE IF NOT EXISTS app_session (
    token_hash VARCHAR(64) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    expires_at BIGINT NOT NULL,
    reauth_until BIGINT
);
CREATE TABLE IF NOT EXISTS mail_account (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(100) NOT NULL,
    email VARCHAR(254) NOT NULL,
    provider_id VARCHAR(40) NOT NULL,
    protocol VARCHAR(30) NOT NULL,
    imap_host VARCHAR(253) NOT NULL,
    imap_port INTEGER NOT NULL,
    imap_security VARCHAR(20) NOT NULL,
    smtp_host VARCHAR(253) NOT NULL,
    smtp_port INTEGER NOT NULL,
    smtp_security VARCHAR(20) NOT NULL,
    username VARCHAR(254) NOT NULL,
    auth_type VARCHAR(20) NOT NULL,
    secret_cipher TEXT NOT NULL,
    identities_json TEXT NOT NULL,
    save_sent_copy BOOLEAN NOT NULL DEFAULT FALSE,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    jmap_url VARCHAR(2048),
    UNIQUE (owner_id, email)
);
CREATE TABLE IF NOT EXISTS send_attempt (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    request_hash VARCHAR(64) NOT NULL,
    delivery_status VARCHAR(20) NOT NULL,
    message_id VARCHAR(254),
    sent_copy_saved BOOLEAN NOT NULL,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL
);
CREATE TABLE IF NOT EXISTS mail_draft (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    slot VARCHAR(80) NOT NULL,
    revision VARCHAR(36) NOT NULL,
    payload MEDIUMTEXT,
    list_preview MEDIUMTEXT,
    updated_at BIGINT NOT NULL,
    deleted BOOLEAN NOT NULL DEFAULT FALSE,
    UNIQUE (revision),
    FOREIGN KEY (account_id) REFERENCES mail_account(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mail_draft_file (
    draft_id VARCHAR(36) NOT NULL,
    position_index INTEGER NOT NULL,
    file_id VARCHAR(80) NOT NULL,
    file_name VARCHAR(200) NOT NULL,
    file_size INTEGER NOT NULL,
    file_sha256 CHAR(64),
    file_content MEDIUMBLOB NOT NULL,
    PRIMARY KEY (draft_id, position_index),
    FOREIGN KEY (draft_id) REFERENCES mail_draft(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mail_cache (
    id VARCHAR(64) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    conversation_id VARCHAR(64) NOT NULL,
    received_at BIGINT NOT NULL,
    summary_json TEXT NOT NULL,
    detail_json MEDIUMTEXT,
    outgoing BOOLEAN NOT NULL,
    participants_json TEXT NOT NULL,
    blind_copy BOOLEAN NOT NULL DEFAULT FALSE,
    search_ready BOOLEAN NOT NULL DEFAULT FALSE,
    body_cached_at BIGINT,
    detached BOOLEAN NOT NULL DEFAULT FALSE
);
CREATE TABLE IF NOT EXISTS sent_attachment (
    request_id VARCHAR(36) NOT NULL,
    part_index INTEGER NOT NULL,
    cache_id VARCHAR(64) NOT NULL,
    file_name VARCHAR(200) NOT NULL,
    file_content MEDIUMBLOB NOT NULL,
    PRIMARY KEY (request_id, part_index),
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS oauth_flow (
    id VARCHAR(64) PRIMARY KEY,
    state_hash VARCHAR(64) NOT NULL UNIQUE,
    owner_id VARCHAR(36) NOT NULL,
    provider VARCHAR(30) NOT NULL,
    email VARCHAR(254) NOT NULL,
    display_name VARCHAR(100) NOT NULL,
    account_id VARCHAR(36),
    verifier_cipher TEXT NOT NULL,
    flow_status VARCHAR(30) NOT NULL,
    error_message VARCHAR(300),
    expires_at BIGINT NOT NULL
);
CREATE TABLE IF NOT EXISTS oauth_grant (
    account_id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    provider VARCHAR(30) NOT NULL,
    access_cipher TEXT NOT NULL,
    refresh_cipher TEXT NOT NULL,
    expires_at BIGINT NOT NULL
);
CREATE TABLE IF NOT EXISTS mail_contact (
    cache_id VARCHAR(64) NOT NULL,
    contact_id CHAR(64) NOT NULL,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    conversation_id VARCHAR(64) NOT NULL,
    received_at BIGINT NOT NULL,
    outgoing BOOLEAN NOT NULL,
    unread BOOLEAN NOT NULL,
    in_trash BOOLEAN NOT NULL,
    own_account BOOLEAN NOT NULL,
    contact_email VARCHAR(254) NOT NULL,
    contact_name VARCHAR(200) NOT NULL,
    PRIMARY KEY (cache_id, contact_id),
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS mobile_push_device (
    id VARCHAR(36) PRIMARY KEY,
    session_hash VARCHAR(64) NOT NULL,
    platform VARCHAR(7) NOT NULL,
    token_cipher TEXT NOT NULL,
    token_hash CHAR(64) NOT NULL UNIQUE,
    enabled_at BIGINT NOT NULL,
    FOREIGN KEY (session_hash) REFERENCES app_session(token_hash) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mobile_push_event (
    id CHAR(64) PRIMARY KEY,
    device_id VARCHAR(36) NOT NULL,
    session_hash VARCHAR(64) NOT NULL,
    next_attempt BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    completed BOOLEAN NOT NULL DEFAULT FALSE,
    preview_title VARCHAR(200),
    preview_body VARCHAR(300),
    FOREIGN KEY (device_id) REFERENCES mobile_push_device(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS push_preference (
    owner_id VARCHAR(36) PRIMARY KEY,
    show_preview BOOLEAN NOT NULL DEFAULT TRUE,
    updated_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS push_webhook (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(80) NOT NULL,
    kind VARCHAR(20) NOT NULL,
    url_cipher TEXT NOT NULL,
    token_cipher TEXT,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,
    created_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS push_webhook_event (
    id CHAR(64) PRIMARY KEY,
    webhook_id VARCHAR(36) NOT NULL,
    owner_id VARCHAR(36) NOT NULL,
    title VARCHAR(200) NOT NULL,
    body VARCHAR(300) NOT NULL,
    account_name VARCHAR(120) NOT NULL DEFAULT '',
    received_at BIGINT NOT NULL,
    next_attempt BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    completed BOOLEAN NOT NULL DEFAULT FALSE,
    FOREIGN KEY (webhook_id) REFERENCES push_webhook(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS scheduled_send (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    request_id VARCHAR(36) NOT NULL UNIQUE,
    send_at BIGINT NOT NULL,
    payload_json MEDIUMTEXT NOT NULL,
    status VARCHAR(20) NOT NULL,
    last_error VARCHAR(500),
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    FOREIGN KEY (account_id) REFERENCES mail_account(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS scheduled_send_attachment (
    scheduled_id VARCHAR(36) NOT NULL,
    position_index INTEGER NOT NULL,
    file_name VARCHAR(200) NOT NULL,
    file_content MEDIUMBLOB NOT NULL,
    PRIMARY KEY (scheduled_id, position_index),
    FOREIGN KEY (scheduled_id) REFERENCES scheduled_send(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS conversation_preference (
    owner_id VARCHAR(36) NOT NULL,
    conversation_id VARCHAR(64) NOT NULL,
    snoozed_until BIGINT,
    muted BOOLEAN NOT NULL DEFAULT FALSE,
    archived_at BIGINT,
    updated_at BIGINT NOT NULL,
    PRIMARY KEY (owner_id, conversation_id)
);

CREATE TABLE IF NOT EXISTS mail_label (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(60) NOT NULL,
    color VARCHAR(16) NOT NULL,
    created_at BIGINT NOT NULL,
    UNIQUE (owner_id, name)
);

CREATE TABLE IF NOT EXISTS mail_message_label (
    owner_id VARCHAR(36) NOT NULL,
    message_key VARCHAR(255) NOT NULL,
    label_id VARCHAR(36) NOT NULL,
    created_at BIGINT NOT NULL,
    PRIMARY KEY (owner_id, message_key, label_id),
    FOREIGN KEY (label_id) REFERENCES mail_label(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS mail_message_triage (
    owner_id VARCHAR(36) NOT NULL,
    message_key VARCHAR(255) NOT NULL,
    pinned BOOLEAN NOT NULL DEFAULT FALSE,
    snoozed_until BIGINT,
    updated_at BIGINT NOT NULL,
    PRIMARY KEY (owner_id, message_key)
);

CREATE TABLE IF NOT EXISTS mail_rule (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(100) NOT NULL,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,
    match_from VARCHAR(200) NOT NULL DEFAULT '',
    match_subject VARCHAR(200) NOT NULL DEFAULT '',
    match_body VARCHAR(200) NOT NULL DEFAULT '',
    match_has_attachment BOOLEAN NOT NULL DEFAULT FALSE,
    action_mark_read BOOLEAN NOT NULL DEFAULT FALSE,
    action_archive BOOLEAN NOT NULL DEFAULT FALSE,
    action_spam BOOLEAN NOT NULL DEFAULT FALSE,
    action_trash BOOLEAN NOT NULL DEFAULT FALSE,
    action_move_folder VARCHAR(256),
    action_label_id VARCHAR(36),
    created_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS mail_template (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(100) NOT NULL,
    shortcut VARCHAR(40) NOT NULL DEFAULT '',
    subject VARCHAR(300) NOT NULL DEFAULT '',
    body_text TEXT NOT NULL,
    body_html TEXT,
    updated_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS mail_saved_search (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(80) NOT NULL,
    query VARCHAR(500) NOT NULL,
    icon VARCHAR(32) NOT NULL DEFAULT 'search',
    created_at BIGINT NOT NULL
);

-- A provider locator is a position, not the primary key of the cached message.
CREATE TABLE IF NOT EXISTS mail_membership (
    cache_id VARCHAR(64) NOT NULL,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    folder_key CHAR(64) NOT NULL,
    folder_path VARCHAR(512) NOT NULL,
    folder_role VARCHAR(24) NOT NULL,
    locator_hash CHAR(64) NOT NULL,
    locator_id TEXT NOT NULL,
    uid_validity BIGINT,
    remote_uid BIGINT,
    received_at BIGINT NOT NULL,
    unread BOOLEAN NOT NULL,
    starred BOOLEAN NOT NULL,
    snippet VARCHAR(512),
    PRIMARY KEY (cache_id,folder_key),
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mailbox_sync_state (
    account_id VARCHAR(36) NOT NULL,
    folder_key CHAR(64) NOT NULL,
    folder_path VARCHAR(512) NOT NULL,
    account_version BIGINT NOT NULL,
    uid_validity BIGINT,
    next_uid BIGINT,
    highest_modseq BIGINT,
    window_min_uid BIGINT,
    jmap_state TEXT,
    synced_at BIGINT NOT NULL,
    PRIMARY KEY (account_id,folder_key),
    FOREIGN KEY (account_id) REFERENCES mail_account(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS mail_move_undo (
    cache_id VARCHAR(64) PRIMARY KEY,
    token VARCHAR(36) NOT NULL,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    account_version BIGINT NOT NULL,
    current_locator TEXT NOT NULL,
    previous_roles TEXT NOT NULL,
    expected_roles TEXT NOT NULL,
    expires_at BIGINT NOT NULL,
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE,
    FOREIGN KEY (account_id) REFERENCES mail_account(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS mail_rule_job (
    cache_id VARCHAR(64) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    account_id VARCHAR(36) NOT NULL,
    account_version BIGINT NOT NULL,
    queued_at BIGINT NOT NULL,
    notify_new BOOLEAN NOT NULL,
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mail_rule_run (
    cache_id VARCHAR(64) NOT NULL,
    rule_id VARCHAR(36) NOT NULL,
    status VARCHAR(16) NOT NULL,
    started_at BIGINT NOT NULL,
    PRIMARY KEY (cache_id,rule_id),
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE,
    FOREIGN KEY (rule_id) REFERENCES mail_rule(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS mail_search_document (
    doc_id BIGINT AUTO_INCREMENT PRIMARY KEY,
    cache_id VARCHAR(64) NOT NULL UNIQUE,
    FOREIGN KEY (cache_id) REFERENCES mail_cache(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mail_search_gram (
    gram INTEGER NOT NULL,
    doc_id BIGINT NOT NULL,
    PRIMARY KEY (gram,doc_id),
    FOREIGN KEY (doc_id) REFERENCES mail_search_document(doc_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS mail_storage_policy (
    owner_id VARCHAR(36) PRIMARY KEY,
    retention_days INTEGER NOT NULL DEFAULT 0,
    max_mib INTEGER NOT NULL DEFAULT 0,
    FOREIGN KEY (owner_id) REFERENCES app_owner(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS app_owner_identity (
    provider VARCHAR(20) NOT NULL,
    subject VARCHAR(255) NOT NULL,
    owner_id VARCHAR(36) NOT NULL,
    email VARCHAR(254),
    created_at BIGINT NOT NULL,
    PRIMARY KEY (provider, subject)
);

CREATE TABLE IF NOT EXISTS social_auth_flow (
    id VARCHAR(64) PRIMARY KEY,
    state_hash VARCHAR(64) NOT NULL UNIQUE,
    provider VARCHAR(20) NOT NULL,
    verifier_cipher TEXT NOT NULL,
    flow_status VARCHAR(30) NOT NULL,
    auth_json_cipher TEXT,
    error_message VARCHAR(300),
    expires_at BIGINT NOT NULL,
    reauth_session VARCHAR(64)
);

CREATE TABLE IF NOT EXISTS api_token (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    name VARCHAR(100) NOT NULL,
    token_prefix VARCHAR(20) NOT NULL,
    token_hash VARCHAR(64) NOT NULL UNIQUE,
    scopes VARCHAR(200) NOT NULL,
    allowed_account_ids VARCHAR(2000),
    created_at BIGINT NOT NULL,
    last_used_at BIGINT,
    expires_at BIGINT
);

CREATE TABLE IF NOT EXISTS mcp_audit_log (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    token_id VARCHAR(64) NOT NULL,
    token_name VARCHAR(100) NOT NULL,
    token_prefix VARCHAR(24) NOT NULL,
    tool_name VARCHAR(64) NOT NULL,
    outcome VARCHAR(20) NOT NULL,
    summary VARCHAR(300) NOT NULL,
    duration_ms INTEGER NOT NULL DEFAULT 0,
    created_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_oauth_client (
    client_id VARCHAR(64) PRIMARY KEY,
    client_name VARCHAR(120) NOT NULL,
    redirect_uris_json TEXT NOT NULL,
    created_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_oauth_code (
    code_hash VARCHAR(64) PRIMARY KEY,
    client_id VARCHAR(64) NOT NULL,
    owner_id VARCHAR(36) NOT NULL,
    redirect_uri VARCHAR(500) NOT NULL,
    scopes VARCHAR(200) NOT NULL,
    allowed_account_ids VARCHAR(2000),
    code_challenge VARCHAR(128) NOT NULL,
    code_challenge_method VARCHAR(16) NOT NULL,
    expires_at BIGINT NOT NULL,
    used BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS mcp_oauth_token (
    id VARCHAR(36) PRIMARY KEY,
    owner_id VARCHAR(36) NOT NULL,
    client_id VARCHAR(64) NOT NULL,
    client_name VARCHAR(120) NOT NULL,
    token_prefix VARCHAR(24) NOT NULL,
    access_token_hash VARCHAR(64) NOT NULL UNIQUE,
    refresh_token_hash VARCHAR(64) UNIQUE,
    scopes VARCHAR(200) NOT NULL,
    allowed_account_ids VARCHAR(2000),
    created_at BIGINT NOT NULL,
    last_used_at BIGINT,
    expires_at BIGINT NOT NULL,
    refresh_expires_at BIGINT NOT NULL,
    revoked BOOLEAN NOT NULL DEFAULT FALSE
);
