# Redmine MCP Server

Connect MCP clients to the projects, issues, wikis, and users already managed by
Redmine. The plugin runs inside the Redmine process and exposes a Streamable HTTP
endpoint at `POST /mcp`; it uses Redmine's own users, authentication, permissions,
visibility rules, settings, and database instead of creating a parallel service.

Every tool runs as the authenticated Redmine user. Redmine permissions and record
visibility limit what that user can access, and OAuth2 scopes can narrow access
further. The endpoint is disabled after installation and, once enabled, starts in
read-only mode.

## Quickstart

### 1. Install the plugin

Redmine 6.1 or later is required. From the root of a compatible Redmine checkout,
place this repository at `plugins/redmine_mcp_plugin`, install dependencies, and
run the required plugin migration:

```sh
git clone https://github.com/joaoperfig/redmine_mcp_plugin.git plugins/redmine_mcp_plugin
bundle install
bin/rails redmine:plugins:migrate NAME=redmine_mcp_plugin RAILS_ENV=production
```

Restart the Redmine application using the procedure for your deployment. Redmine
supplies the supported Ruby, Rails, database, and application-server environment;
this plugin is not a standalone Rails application.

### 2. Enable and configure the endpoint

For the shortest first connection, use a Redmine API key:

1. In **Administration > Settings > API**, enable the REST web service.
2. In **Administration > Plugins > Redmine MCP Server > Configure**, enable the
   MCP endpoint. Leave **REST API key** and **Read-only mode** enabled.
3. Save the settings, then copy an active Redmine user's API access key from that
   user's **My account** page.

The REST API setting is also required for OAuth2 and HTTP Basic authentication.
Session-cookie authentication does not depend on it.

### 3. Configure an MCP client

Point the client at the Redmine base URL followed by `/mcp` and send the user's API
key in `X-Redmine-API-Key`. A typical HTTP MCP configuration looks like this:

```json
{
  "mcpServers": {
    "redmine": {
      "type": "http",
      "url": "https://redmine.example.com/mcp",
      "headers": {
        "X-Redmine-API-Key": "YOUR_API_KEY"
      }
    }
  }
}
```

Configuration keys vary by client. If the client manages OAuth2 authorization,
omit the API-key header and use the OAuth flow described under
[Authentication](#authentication).

### 4. Verify the connection

Call the read-only `whoami` tool directly to confirm the endpoint, credentials,
and effective server mode:

```sh
curl --fail-with-body https://redmine.example.com/mcp \
  --header 'Content-Type: application/json' \
  --header 'Accept: application/json, text/event-stream' \
  --header 'MCP-Protocol-Version: 2026-07-28' \
  --header 'Mcp-Method: tools/call' \
  --header 'Mcp-Name: whoami' \
  --header 'X-Redmine-API-Key: YOUR_API_KEY' \
  --data '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"whoami","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"curl","version":"1.0"}}}}'
```

A successful JSON-RPC response contains `result.structuredContent` with the
Redmine user's identity, `authentication_mode` set to `api_key`, and
`read_only_server` set to `true`. The configured MCP client can now discover the
other tools with `tools/list`.

## Authentication

Authentication modes are independently configurable under **Administration >
Plugins > Redmine MCP Server**.

| Mode | Default | Client credential and access |
|---|---:|---|
| OAuth2 | On | Send `Authorization: Bearer TOKEN`. Redmine issues per-user tokens whose scopes can narrow the user's permissions. |
| API key | On | Send `X-Redmine-API-Key: KEY`. The key carries the user's full permissions without OAuth scope narrowing. |
| HTTP Basic | Off | Send a username and password, or an API key as the username. Accounts with two-factor authentication enabled cannot use this mode. |
| Session cookie | Off | Reuse a logged-in browser session. Intended for browser-based clients and protected by the endpoint's Origin check. |

OAuth2 clients can be registered under **Administration > Applications**. The
plugin publishes protected-resource and authorization-server metadata at:

```text
/.well-known/oauth-protected-resource
/.well-known/oauth-protected-resource/mcp
/.well-known/oauth-authorization-server
```

The protected-resource metadata and the `/mcp` authentication challenge advertise
`view_issues view_project view_wiki_pages view_issue_watchers view_time_entries view_private_notes`
as the read bootstrap scopes for an initial client handshake. When read-only mode
is off, they also advertise the write scopes ticked under **Write scopes requested
at sign-in** on the plugin's settings page, by default
`add_issues add_issue_notes manage_versions edit_wiki_pages set_notes_private`.
Clients that never act on a step-up challenge, such as claude.ai connectors,
therefore still receive a write-capable token. Private-note scopes are included
because private notes are routine team discussion; the user's role still decides
what they can see or set. `admin` is requested only through a step-up challenge.

The OAuth application must allow every advertised scope: Doorkeeper rejects an
authorization request that asks for any scope the application lacks, so every
sign-in through it fails with `invalid_scope`. The settings page warns about any
application under Administration > Applications that lacks a requested scope.
After turning read-only off, users must reconnect so their client requests a new
token; some clients cache the advertised scopes for several minutes.

Updating the plugin never adds a scope to that request. When an update brings a
write tool with a new scope, such as `log_time`, allow the scope in every OAuth
application first, then tick it in the settings. Until then, an OAuth client
whose token lacks the scope does not see the tool, and a call to it gets a plain
403 instead of a step-up challenge it could not satisfy. Existing tokens keep
working throughout; users reconnect only when they want the new tool.

Dynamic client registration (RFC 7591) is optional and disabled by default.
Enabling it exposes `POST /oauth/registration` so public MCP clients can register
before completing Authorization Code with PKCE.

Authentication is only the first boundary: a tool must also be allowed by the
user's Redmine permissions, OAuth scopes when present, and Redmine's record
visibility rules. See [Plugin architecture](ARCHITECTURE.md) for the request
flow, Origin policy, authorization layers, and other security invariants.

## Tools and write access

The available tool list varies with the authenticated user's access. Read-only
mode is on by default; while it is on, write tools are absent from `tools/list` and
are refused by `tools/call`.

For OAuth2 callers, `tools/list` reflects Redmine role permissions rather than
the current token's narrower scopes. A role-permitted tool can therefore be
discovered before scope elevation, but `tools/call` still enforces the current
token scopes; tools denied by the user's role remain hidden. A tool is also
hidden when the token lacks its scope and a new sign-in would not request it,
because reconnecting could not make it usable. `list_issue_custom_fields`
follows `add_issues`, `edit_issues` and `edit_own_issues` this way, so in
read-only mode it is listed only for tokens that already hold one of them.
`update_issue` follows `edit_issues`, or `edit_own_issues` for users whose role
may edit only their own issues; tick the one your users need as a sign-in scope
to offer the tool to OAuth clients.

| Capability | Tools | Required Redmine permission |
|---|---|---|
| Identity | `whoami` | None |
| Projects | `list_projects`, `get_project` | `view_project` |
| Issues | `search_issues` (filters include text, optionally in notes, status, assignee, tracker, version, author, category, dates, and custom fields marked as filters), `get_issue` | `view_issues`; notes search skips private notes without `view_private_notes` |
| Attachments | `get_attachment` (images as images the model can see, UTF-8 text as text; see [Attachments](#attachments)) | `view_issues` or `view_wiki_pages` to use the tool; each attachment also needs its container's view permission, such as `view_issues` for an issue's files |
| Wiki pages | `list_wiki_pages`, `get_wiki_page` (optionally with a paginated page of its attachments' metadata) | `view_wiki_pages` |
| Metadata | `list_enumerations` (trackers and priorities), `list_statuses` (issue statuses, with whether each closes an issue) | None |
| Versions | `list_versions` (a project's versions; optional `include_time_totals`) | `view_issues`; time totals also require `view_time_entries` |
| Time entries | `list_time_entry_activities`, `list_time_entry_fields` | None; project-scoped results follow project visibility |
| List time entries | `list_time_entries` (all visible projects, one project tree, or one issue) | `view_time_entries`; project and issue contexts also require it on the named project; results follow project and role time-entry visibility |
| Users | `list_users` | Filtered by Redmine principal visibility |
| Groups | `get_group` (by name or id; optional `include_users`) | Filtered by Redmine group visibility |
| Issue custom fields | `list_issue_custom_fields` (pass `project` for a new issue, or `issue_id` for the fields you can change on an existing one, optionally after a `tracker` or `status` change) | `view_issues`, plus `add_issues` on the project, or permission to edit the issue |
| Create an issue | `create_issue` (fields listed below the table) | `add_issues`; read-only mode must be disabled |
| Update an issue | `update_issue` (fields listed below the table; also `status`, which follows the workflow, and an optional `notes` entry, private with `private_notes`, saved in the same history entry) | `edit_issues`, or `edit_own_issues` on your own issues; notes need `add_issue_notes`, private notes `set_notes_private`; read-only mode must be disabled; for OAuth clients, `edit_issues` or `edit_own_issues` must be ticked as a sign-in scope (neither is by default) |
| Create a version | `create_version` | `manage_versions`; `system` sharing requires administrator rights; read-only mode must be disabled |
| Create or update a wiki page | `create_wiki_page` (replaces the whole text of an existing page) | `edit_wiki_pages`, plus `protect_wiki_pages` for a protected page; read-only mode must be disabled |
| Add an issue note | `add_issue_note` | `add_issue_notes`; private notes also require `set_notes_private`; read-only mode must be disabled |
| Log time | `log_time` | `log_time` on the issue's project or on a visible project directly; pass either `issue_id` or `project`; supports time-entry custom fields; the entry is always attributed to the authenticated user; read-only mode must be disabled; for OAuth clients, `log_time` must be ticked as a sign-in scope (it is not by default) |
| Attach a file | `request_attachment_upload` (a single-use upload URL), then `add_issue_attachment` or `add_wiki_page_attachment`; see [Uploading files](#uploading-files) | To attach to an issue: `add_issue_notes`, `edit_issues`, or `edit_own_issues` on your own issues. To attach to a wiki page: `edit_wiki_pages`, plus `protect_wiki_pages` for a protected page. Any one of them offers `request_attachment_upload`; read-only mode must be disabled |

`create_issue` and `update_issue` take the same issue fields: `subject`,
`description` (an empty string clears it), `tracker`, `priority`, `assigned_to`
(a user or group id, a user login, or a group name when Redmine allows group
assignment; an empty string or null unassigns), `start_date` and `due_date` (YYYY-MM-DD),
`done_ratio`, `estimated_hours`, `category` and `fixed_version` (name or id),
`parent_issue_id`, `is_private`, and `custom_fields` (by id or name; see
`list_issue_custom_fields`). On update, omitting a field leaves it unchanged
and null clears the dates, hours, category, version and parent. Redmine's own
rules decide which fields the caller may set: role permissions such as
`manage_subtasks` and `set_issues_private`, the workflow's read-only fields,
and values derived from subtasks. A field the caller cannot set is refused with
an error instead of being silently ignored.

`list_time_entry_fields` resolves an issue or project and returns the required
time-log fields plus the time-entry custom fields the caller can see, including
each field's id, name, format, required flag, default and possible values. Pass
those values to `log_time` as `custom_fields`, a list of `{id or name, value}`
entries like the issue tools take (an object keyed by field id or name is still
accepted for older clients). When `list_time_entry_fields` is given only a
project, its `required_fields` omits `issue_id` unless Redmine itself makes that
field mandatory for every time entry.

`list_time_entries` lists visible time entries across all projects, or narrows
to one project tree or issue. Omit `project` and `issue_id` for a global query;
pass `project` to include its subprojects by default (`include_subprojects: false`
for the exact project), or `issue_id` for one issue. Optional `user_id`,
`activity_id`, and spent-on date filters narrow the results. `total_hours` is
summed over the full filtered set, not just the returned page. Results follow
Redmine's role-level time-entry visibility, and issue id/subject are omitted when
the caller cannot read the issue. For a question such as hours spent by one
person last week, resolve them with `list_users(name: "Sam")`, then call
`list_time_entries` with the returned `user_id` and the spent-on dates, omitting
`project` and `issue_id`.

Tool arguments are validated against their declared schemas. Every tool that
takes an issue names it `issue_id`; `get_issue` and `add_issue_note` still accept
their older `id` argument so existing clients keep working. The paginated
tools (`list_projects`, `search_issues`, `list_wiki_pages`, `list_users`, and
`list_time_entries`) support `limit` and `offset`, report pagination metadata,
and cap each page at the configured maximum (100 by default, with an absolute
maximum of 1000).

### Tools from other plugins

Another Redmine plugin can expose its own tools on this endpoint instead of
running a second MCP server. Each tool is a subclass of
`RedmineMcpPlugin::Tools::Base`, so it passes through the same discovery,
read-only, permission, and OAuth scope checks as the built-in tools. Register the
classes from that plugin's `init.rb`:

```ruby
if Redmine::Plugin.installed?(:redmine_mcp_plugin)
  RedmineMcpPlugin::Registry.register(MyPlugin::Tools::DoSomething, plugin: :my_plugin)
end
```

Registration fails at boot when a class does not inherit `Tools::Base`, reuses a
built-in tool name, or declares a permission this plugin has no OAuth scope tier
for (or one in the wrong tier for a read or write tool). Registering the same
tool name again replaces the earlier class. The settings page's Tools tab shows
which plugin registered each external tool. A write tool's permission is offered
as a sign-in scope like the built-in ones and is requested only once an
administrator ticks it.

## Prompts

The server also exposes user-invoked prompts through `prompts/list` and
`prompts/get`. Prompts are stored in the database and managed from the plugin
settings' Prompts tab, so an administrator can add, rename, or delete them
without a code change. A prompt renders instruction text the model then carries
out with the read tools above; the prompt itself reads no Redmine records, so
prompts are offered to every authenticated user and cannot widen what the caller
may see.

A fresh install seeds two prompts:

| Prompt | Purpose |
|---|---|
| `generate_changelog` | Produce an Athena-style changelog for the visible issues of one project version filtered by a single tracker. Takes a single optional `request` argument: free text describing the desired changelog (which version, optional tracker, optional format notes). It may be omitted; the skill then asks what you want and resolves scope interactively through the read tools, defaulting to the house Athena format. |
| `qa_ticket_history_report` | Produce a scoped QA ticket-history report with São Paulo business-hour ownership, retest counting, and Dev/QA identification. Takes one optional `request`: free text naming a project/category/version and/or period, plus any format or calendar overrides. It may be omitted; the skill asks only for missing or ambiguous scope, proposes returned/reproved statuses from the real catalog for confirmation, and then uses the read tools. Weekends are excluded, holidays are not accounted for, and an open issue's ongoing owner interval is excluded from totals. |

Every prompt takes a single optional free-text `request` argument. The server
offers no prompt-argument completion capability. Request text is represented
losslessly as one inert JSON string and is never dereferenced, so a long body,
path, URL, or delimiter-like text in your notes is accepted rather than refused.
The seeded skills are read-only, and every read tool they name independently
enforces the caller's permissions and record visibility.

### Editing the prompts and tool descriptions

**Administration > Plugins > Redmine MCP Server > Configure** has two tabs of
model-facing text:

* **Prompts**: the stored prompts, and the server instructions every client
  receives when it connects.
* **Tools**: each tool's description and each parameter's description, as
  sent in `tools/list`. Parameter names, types, and required parameters are not
  editable, because every call is validated against them. Clients usually fetch
  the tool list once per connection, so edits apply when they reconnect.

Each stored prompt has a **Name**, a **Machine name**, a **Description**, and its
**Prompt** text. **Save** updates the record and **Delete** removes it; the form
at the bottom adds another prompt, so the number of prompts is unlimited. The
machine name is the identifier MCP clients pass to `prompts/get`; it accepts
lower-case letters, numbers, and underscores only and must be unique. Renaming
it changes how clients invoke the prompt. Prompts are listed in creation order
and paginate after 25. Deleting either seeded prompt, or both, is supported: the
server simply exposes the records that remain.

In a prompt's text, `{{request}}` marks where the caller's `request` goes,
together with the framing that tells the model to treat it as data. A text
without the marker gets that section appended at the end, so an edit cannot
drop the request. The prompt textarea starts at the height of an issue
description and remains user-resizable.

The server instructions and tool description fields start with the built-in
default. One left at its default stores nothing, so it keeps following the
default when the plugin is updated; clearing it, or **Restore default**, goes
back to the default. Prompt bodies are stored as entered and cannot be blank.

## Attachments

`get_attachment` returns one attachment's content to the model, by attachment
id (from `get_issue` or `get_wiki_page` with `include_attachments: true`). It
works for files on issues, wiki pages, documents, project files, versions, news
and forum messages, as long as the user can see them in Redmine. Files on
containers added by other plugins are not returned.

- PNG, JPEG, GIF and WebP images are returned as images, which clients pass to
  the model as pictures. The type is read from the file itself. Images over
  3.75 MiB or over 8000 pixels on a side are refused, which keeps them within
  what model APIs accept.
- UTF-8 text, including source code and logs, is returned as text, 100,000
  characters per call. `has_more` and `total_chars` tell the model to call again
  with `offset` for the rest.
- Files typed or named as HTML or SVG are never returned, and neither are other
  types such as PDF or Office files. These are refused with the attachment's
  `human_download_url`, as are files over 5 MiB.

OAuth tokens need the scope for the attachment's container, such as
`view_issues` for an issue's files or `view_wiki_pages` for a wiki page's.
Files on documents, project files, news and forum messages need scopes a
sign-in does not request, so OAuth clients cannot read them yet; API-key
clients can, as the user's roles allow.

### Uploading files

A model writes every tool argument out as text, so it cannot sensibly send a
screenshot or a PDF as base64. Files therefore reach Redmine over plain HTTP,
and the model only passes a short token along:

1. `request_attachment_upload` returns a single-use `upload_url`.
2. The client posts the file to that URL as the multipart form field `file`,
   for example `curl -F 'file=@report.pdf' '<upload_url>'`. The JSON response
   contains an `upload_token`.
3. `add_issue_attachment` or `add_wiki_page_attachment` attaches the upload,
   optionally with a `description`.

This needs a client that can make HTTP requests on its own, such as a coding
agent with a shell. Any file type works; Redmine's attachment settings (maximum
size, allowed and denied extensions) apply as they do in the web interface.

The upload URL is the only credential of the upload request, so treat it like a
password until it is used. It takes exactly one request, expires after 15
minutes, and stops working when the endpoint is disabled or read-only. All it
can do is store one pending file in the name of the user who asked for it;
attaching that file is a normal tool call with the user's permissions and the
token's OAuth scopes, and only the same user can attach it. A user holds at
most 20 unused URLs. Uploads that are never attached stay pending like those of
an abandoned web form, and `bin/rails redmine:attachments:prune` removes them.

## Resources (issue attachments)

The server declares the `resources` capability for one thing: the bytes of a file
attached to a visible issue. It is application- or user-selected context, not a
model-driven tool. `resources/list` is empty and `resources/templates/list`
publishes a single template:

```
redmine://issues/{issue_id}/attachments/{attachment_id}
```

Call `get_issue` with `include_attachments: true` to discover concrete
attachments: each is returned as metadata (including its `resource_uri` and a
credential-free `human_download_url`) and as a `resource_link` content block a
resource-aware client can select. Fetch the bytes with `resources/read` on the
`resource_uri`. The read runs as the authenticated user and rechecks issue and
attachment visibility every time, so a URI is not a capability.

Safe UTF-8 text is returned as `text`; every other type, including HTML and SVG,
is returned as a base64 `blob`. One read is capped at 5 MiB; a larger but visible
attachment is refused with a pointer to its `human_download_url`, which a user
already signed in to Redmine can open in a browser. The capability offers no
subscriptions or change notifications. OAuth callers need the `view_issues` scope
and are challenged to elevate to it when a narrower token is presented.

## Protocol behavior

The server accepts and advertises MCP revisions `2026-07-28`, `2025-11-25`, and
`2025-06-18`. Clients using the newest revision use the stateless
`server/discover` flow; compatibility clients use the `initialize` handshake
with either older revision.

The transport returns one JSON response per authenticated `POST /mcp`. It does not
provide SSE, server-to-client streams, transport sessions, or JSON-RPC batching.
After the endpoint's shared security gates pass, `GET /mcp` and `DELETE /mcp`
return 405. Non-browser clients normally omit `Origin`; every supplied Origin
must match the Redmine base URL or an additional origin configured by an
administrator.

## Development

This repository must be developed and tested as `plugins/redmine_mcp_plugin`
inside a compatible Redmine checkout. Run Rails, Rake, Bundler, migration, and
test commands from the Redmine root:

```sh
bundle install
bin/rails redmine:plugins:migrate NAME=redmine_mcp_plugin RAILS_ENV=development
bin/rails redmine:plugins:test NAME=redmine_mcp_plugin RAILS_ENV=test
RAILS_ENV=test bin/rails test plugins/redmine_mcp_plugin/test/unit/mcp_server_test.rb
```

See the [coding agent guide](AGENTS.md) for repository conventions and the
[architecture document](ARCHITECTURE.md) before changing protocol or
security boundaries. Redmine's official [plugin development
tutorial](https://www.redmine.org/projects/redmine/wiki/Plugin_Tutorial) is useful
background, but its examples target older Redmine versions; this repository's
current behavior, tests, and supported Redmine APIs take precedence.

## License

This plugin is distributed under the GNU General Public License version 2 or
later. See [LICENSE](LICENSE).
