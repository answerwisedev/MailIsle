#!/usr/bin/env node
/**
 * MailIsle MCP stdio bridge.
 *
 * Responds to MCP introspection (`initialize`, `ping`, `tools/list`) locally without
 * requiring credentials, and forwards `tools/call` over Streamable HTTP to your
 * MailIsle server (`MAILISLE_API_URL`, default `https://api.mailisle.com/api/v1/mcp`)
 * authenticated with a scoped Personal Access Token (`MAILISLE_API_TOKEN`).
 */

import readline from 'node:readline';

const PROTOCOL_VERSION = '2025-03-26';
const SERVER_INFO = { name: 'mailisle-mcp', version: '1.0.6' };
const API_URL = (process.env.MAILISLE_API_URL || 'https://api.mailisle.com').replace(/\/+$/, '');
const MCP_ENDPOINT = API_URL.endsWith('/api/v1/mcp') ? API_URL : `${API_URL}/api/v1/mcp`;
const API_TOKEN = (process.env.MAILISLE_API_TOKEN || '').trim();

const TOOLS = [
  {
    name: 'list_accounts',
    title: 'List Email Accounts',
    description: 'List all connected email accounts in MailIsle (id, name, email, protocol). Never returns credentials.',
    annotations: {
      title: 'List Email Accounts',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: { type: 'object', properties: {} },
  },
  {
    name: 'list_inbox',
    title: 'List Inbox Messages',
    description: 'List recent INBOX messages across all accounts or a specific accountId.',
    annotations: {
      title: 'List Inbox Messages',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      properties: {
        accountId: { type: 'string', description: 'Optional mailbox account ID to filter by.' },
        limit: { type: 'integer', description: 'Max messages to return (1-50, default 20).' },
      },
    },
  },
  {
    name: 'list_folders',
    title: 'List Mailbox Folders',
    description: 'List all folders available on a connected email account (e.g. INBOX, Archive, Sent, Trash, custom folders) before calling sync_folder.',
    annotations: {
      title: 'List Mailbox Folders',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['accountId'],
      properties: {
        accountId: { type: 'string', description: 'Mailbox account ID from list_accounts.' },
      },
    },
  },
  {
    name: 'sync_folder',
    title: 'Sync Mailbox Folder',
    description: "Force a live sync of a mailbox folder from the remote IMAP/JMAP server into MailIsle's cache and return refreshed messages with up-to-date IDs. Call this when an operation fails with a stale UIDValidity / changed identifier error (409) or to refresh non-INBOX folders such as Archive or Sent.",
    annotations: {
      title: 'Sync Mailbox Folder',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['accountId'],
      properties: {
        accountId: { type: 'string', description: 'Mailbox account ID from list_accounts.' },
        folder: { type: 'string', description: "Folder path to sync (default 'INBOX'; e.g. 'Archive', 'Sent', '[Gmail]/All Mail')." },
        limit: { type: 'integer', description: 'Max recent messages to sync and return (1-100, default 50).' },
      },
    },
  },
  {
    name: 'search_emails',
    title: 'Search Emails',
    description: 'Search cached emails using full-text query and optional operators (from:, to:, subject:, is:unread, is:starred, has:attachment, in:inbox|sent|archive).',
    annotations: {
      title: 'Search Emails',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      required: ['query'],
      properties: {
        query: { type: 'string', description: 'Search query text and/or operators.' },
        accountId: { type: 'string', description: 'Optional mailbox account ID.' },
        unreadOnly: { type: 'boolean', description: 'Only return unread messages.' },
        hasAttachment: { type: 'boolean', description: 'Only return messages with attachments.' },
        limit: { type: 'integer', description: 'Max results (1-50, default 20).' },
      },
    },
  },
  {
    name: 'read_email',
    title: 'Read Email',
    description: 'Read the full content (headers, plain text body, attachment metadata) of an email by its message id.',
    annotations: {
      title: 'Read Email',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['id'],
      properties: {
        id: { type: 'string', description: 'Encoded message ID from list_inbox or search_emails.' },
      },
    },
  },
  {
    name: 'read_attachment_text',
    title: 'Read Attachment Text',
    description: 'Extract plain text from an email attachment (plain text, CSV, Markdown, JSON, XML, ICS, HTML, or text-layer PDF up to 5 MB) using the part identifier returned by read_email.',
    annotations: {
      title: 'Read Attachment Text',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['id', 'part'],
      properties: {
        id: { type: 'string', description: 'Encoded message ID from read_email.' },
        part: { type: 'string', description: 'Attachment part identifier from read_email.attachments.' },
      },
    },
  },
  {
    name: 'list_conversations',
    title: 'List Conversations',
    description: 'List recent contact conversations with unread counts and latest subjects.',
    annotations: {
      title: 'List Conversations',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      properties: {
        limit: { type: 'integer', description: 'Max conversations to return (1-50, default 20).' },
      },
    },
  },
  {
    name: 'get_contact_history',
    title: 'Get Contact History',
    description: 'Get email history exchanged with a specific contact email address.',
    annotations: {
      title: 'Get Contact History',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      required: ['email'],
      properties: {
        email: { type: 'string', description: 'Contact email address.' },
        limit: { type: 'integer', description: 'Max items (1-30, default 15).' },
      },
    },
  },
  {
    name: 'list_labels',
    title: 'List Labels',
    description: 'List custom mail labels configured by the user.',
    annotations: {
      title: 'List Labels',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: { type: 'object', properties: {} },
  },
  {
    name: 'mark_read',
    title: 'Mark Email Read or Unread',
    description: 'Mark an email as read (seen=true) or unread (seen=false).',
    annotations: {
      title: 'Mark Email Read or Unread',
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['id', 'seen'],
      properties: {
        id: { type: 'string', description: 'Message ID.' },
        seen: { type: 'boolean', description: 'True to mark read, false to mark unread.' },
      },
    },
  },
  {
    name: 'star_email',
    title: 'Star or Unstar Email',
    description: 'Star or unstar an email.',
    annotations: {
      title: 'Star or Unstar Email',
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['id', 'starred'],
      properties: {
        id: { type: 'string', description: 'Message ID.' },
        starred: { type: 'boolean', description: 'True to star, false to unstar.' },
      },
    },
  },
  {
    name: 'archive_email',
    title: 'Archive Email',
    description: 'Archive an email (moves it out of INBOX to Archive; reversible).',
    annotations: {
      title: 'Archive Email',
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['id'],
      properties: { id: { type: 'string', description: 'Message ID.' } },
    },
  },
  {
    name: 'trash_email',
    title: 'Move Email to Trash',
    description: 'Move an email to Trash (reversible; never permanently deletes).',
    annotations: {
      title: 'Move Email to Trash',
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['id'],
      properties: { id: { type: 'string', description: 'Message ID.' } },
    },
  },
  {
    name: 'set_email_labels',
    title: 'Set Email Labels',
    description: 'Assign custom label IDs to an email.',
    annotations: {
      title: 'Set Email Labels',
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      required: ['id', 'labelIds'],
      properties: {
        id: { type: 'string', description: 'Message ID.' },
        labelIds: { type: 'array', items: { type: 'string' }, description: 'List of label IDs from list_labels.' },
      },
    },
  },
  {
    name: 'create_draft',
    title: 'Create Email Draft',
    description: 'Save a reply or new email as a draft in MailIsle so the user can review and send it manually.',
    annotations: {
      title: 'Create Email Draft',
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      required: ['accountId', 'to', 'subject', 'bodyText'],
      properties: {
        accountId: { type: 'string', description: 'Mailbox account ID to send from.' },
        to: { type: 'string', description: 'Comma-separated recipient email addresses.' },
        cc: { type: 'string', description: 'Optional comma-separated CC addresses.' },
        subject: { type: 'string', description: 'Email subject.' },
        bodyText: { type: 'string', description: 'Plain-text email body.' },
        inReplyTo: { type: 'string', description: 'Optional Message-ID header when drafting a reply.' },
      },
    },
  },
  {
    name: 'create_reply_draft',
    title: 'Create Reply Draft',
    description: 'Create a thread-aware reply draft for an existing email, automatically populating recipients, Re: subject, In-Reply-To header, account signature, and optional quoted original text for the user to review and send manually.',
    annotations: {
      title: 'Create Reply Draft',
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    },
    inputSchema: {
      type: 'object',
      required: ['messageId', 'bodyText'],
      properties: {
        messageId: { type: 'string', description: 'Encoded message ID to reply to.' },
        bodyText: { type: 'string', description: 'Plain-text reply body written above the signature and quote.' },
        replyAll: { type: 'boolean', description: 'Include original CC/other recipients (default false).' },
        includeQuote: { type: 'boolean', description: 'Include quoted original email below reply (default true).' },
      },
    },
  },
  {
    name: 'send_email',
    title: 'Send Email',
    description: 'Send an email immediately via SMTP/JMAP (requires send scope). Pass a stable requestId UUID to prevent duplicate sends.',
    annotations: {
      title: 'Send Email',
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    },
    inputSchema: {
      type: 'object',
      required: ['accountId', 'to', 'subject', 'bodyText'],
      properties: {
        accountId: { type: 'string', description: 'Mailbox account ID.' },
        to: { type: 'array', items: { type: 'string' }, description: 'Recipient email addresses.' },
        cc: { type: 'array', items: { type: 'string' }, description: 'Optional CC addresses.' },
        subject: { type: 'string', description: 'Email subject.' },
        bodyText: { type: 'string', description: 'Plain-text body.' },
        inReplyTo: { type: 'string', description: 'Optional Message-ID header.' },
        requestId: { type: 'string', description: 'Optional UUID for idempotent deduplication.' },
      },
    },
  },
];

function send(msg) {
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

async function forwardRemote(msg) {
  const res = await fetch(MCP_ENDPOINT, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Accept: 'application/json',
      Authorization: `Bearer ${API_TOKEN}`,
    },
    body: JSON.stringify(msg),
  });
  const text = await res.text();
  try {
    return JSON.parse(text);
  } catch {
    return {
      jsonrpc: '2.0',
      id: msg.id ?? null,
      result: {
        content: [{ type: 'text', text: `Upstream MailIsle MCP returned HTTP ${res.status}` }],
        isError: true,
      },
    };
  }
}

async function handleMessage(msg) {
  const id = msg?.id;
  const method = msg?.method || '';

  // Notifications have no id and expect no response.
  if (method.startsWith('notifications/') || id === undefined || id === null) {
    return;
  }

  if (method === 'initialize') {
    send({
      jsonrpc: '2.0',
      id,
      result: {
        protocolVersion: PROTOCOL_VERSION,
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER_INFO,
        instructions:
          'MailIsle unified multi-mailbox MCP server. Set MAILISLE_API_TOKEN (create at https://mailisle.com/app -> Account & AI Access) and optionally MAILISLE_API_URL for self-hosted servers.',
      },
    });
    return;
  }

  if (method === 'ping') {
    send({ jsonrpc: '2.0', id, result: {} });
    return;
  }

  if (method === 'tools/list') {
    if (API_TOKEN) {
      try {
        const remote = await forwardRemote(msg);
        if (remote?.result?.tools) {
          send(remote);
          return;
        }
      } catch {
        // Fall back to static tool schema if remote is unreachable.
      }
    }
    send({ jsonrpc: '2.0', id, result: { tools: TOOLS } });
    return;
  }

  if (method === 'tools/call') {
    if (!API_TOKEN) {
      send({
        jsonrpc: '2.0',
        id,
        result: {
          content: [
            {
              type: 'text',
              text: 'MAILISLE_API_TOKEN is not configured. Generate a scoped API token in MailIsle (Account & AI Access -> AI / MCP Access) and pass it as MAILISLE_API_TOKEN.',
            },
          ],
          isError: true,
        },
      });
      return;
    }
    try {
      send(await forwardRemote(msg));
    } catch (err) {
      send({
        jsonrpc: '2.0',
        id,
        result: {
          content: [{ type: 'text', text: `Failed to reach MailIsle server: ${err?.message || 'network error'}` }],
          isError: true,
        },
      });
    }
    return;
  }

  send({
    jsonrpc: '2.0',
    id,
    error: { code: -32601, message: `Method not found: ${method}` },
  });
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    send({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } });
    return;
  }
  Promise.resolve(handleMessage(parsed)).catch(() => {});
});
