# Plugin architecture

This document describes the architecture implemented in this repository. The
plugin runs inside the Redmine process: it owns the MCP HTTP adapter and tools,
while Redmine supplies the application runtime, identities, authorization,
records, persistence, and test environment. Capabilities not represented below
are outside the current implementation.

For change-specific instructions, read the [MCP core agent guide](docs/mcp-core.md).

## Runtime boundary

```mermaid
flowchart LR
  Client["MCP client"]

  subgraph Host["Redmine host process"]
    Router["Rails router"]

    subgraph Plugin["redmine_mcp_plugin"]
      Routes["config/routes.rb"]
      Controller["McpController"]
      Core["Authenticator, McpServer / MCP::Server,<br/>Registry, Tools::Base &lt; MCP::Tool"]
      Tools["RedmineMcpPlugin::Tools"]
      PluginSettings["RedmineMcpPlugin::Settings"]
    end

    HostServices["ApplicationController, Setting,<br/>User and Doorkeeper"]
    Models["Redmine models and visibility scopes"]
    Database["Redmine database"]
  end

  Client --> Router
  Routes --> Router
  Router --> Controller
  Controller --> Core
  Controller --> PluginSettings
  Core --> HostServices
  Core --> Tools
  Tools --> Models
  PluginSettings --> HostServices
  HostServices --> Database
  Models --> Database
```

The boxes inside `redmine_mcp_plugin` correspond to code owned here:

- [`config/routes.rb`](config/routes.rb) mounts the transport, OAuth metadata,
  and optional dynamic-registration routes into the Rails router.
- [`McpController`](app/controllers/mcp_controller.rb) is the HTTP and security
  boundary for `/mcp`.
- [`McpUploadsController`](app/controllers/mcp_uploads_controller.rb) receives
  files on the single-use URLs of `request_attachment_upload`.
- [`Authenticator`](lib/redmine_mcp_plugin/authenticator.rb),
  [`McpServer`](lib/redmine_mcp_plugin/mcp_server.rb),
  [`Registry`](lib/redmine_mcp_plugin/registry.rb), and
  [`Tools::Base`](lib/redmine_mcp_plugin/tools/base.rb) form the live MCP
  core around the SDK's `MCP::Server` and `MCP::Tool`.
- Classes under [`RedmineMcpPlugin::Tools`](lib/redmine_mcp_plugin/tools/) adapt
  MCP operations to Redmine models.
- [`RedmineMcpPlugin::Settings`](lib/redmine_mcp_plugin/settings.rb) is a typed
  adapter over Redmine's plugin settings.

The remaining boxes are supplied by the host. Rails provides routing, controller
callbacks, rendering, and the `ApplicationController` base class. Redmine provides
`Setting`, `User`, permissions, models, visibility scopes, the database connection,
and the plugin loader. Redmine's Doorkeeper integration authenticates OAuth access
tokens. The plugin does not duplicate those services or maintain a separate user or
record store.

## MCP request flow

`POST /mcp` follows this path. The order is part of the security boundary.

```mermaid
sequenceDiagram
  participant C as MCP client
  participant R as Rails router
  participant MC as McpController
  participant S as RedmineMcpPlugin::Settings
  participant A as Authenticator
  participant H as Redmine and Doorkeeper
  participant SDK as McpServer / MCP::Server
  participant G as Registry
  participant T as Tools::Base subclass
  participant M as Redmine models

  C->>R: POST /mcp
  R->>MC: handle
  MC->>S: require_endpoint_enabled
  MC->>MC: verify_origin
  MC->>A: authenticate
  A->>S: enabled authentication modes
  A->>H: resolve credential and active user
  H-->>A: user and OAuth scopes when applicable
  A-->>MC: authenticated result
  MC->>MC: verify_protocol_version and parse JSON-RPC
  MC->>G: all
  G-->>MC: allowlisted tool classes
  MC->>T: preauthorize registered tools/call
  MC->>T: available_to?(user, retained OAuth scopes)
  MC->>SDK: build(tools, user/auth context)
  MC->>SDK: handle(message)

  alt tools/list
    SDK-->>MC: descriptors for mounted tools
  else tools/call
    SDK->>SDK: resolve mounted tool and validate arguments
    SDK->>T: call(server_context, arguments)
    T->>S: repeat read-only gate
    T->>H: repeat declared permission gate
    T->>M: perform through applicable Redmine APIs
    M-->>T: result
    T-->>SDK: MCP::Tool::Response
  end

  SDK-->>MC: JSON-RPC response
  MC-->>C: HTTP response
```

The symbols in the sequence are implemented as follows:

1. The Rails router uses [`config/routes.rb`](config/routes.rb) to send `POST`
   to `McpController#handle`. `GET` and `DELETE` reach `#stream` and `#terminate`,
   which return 405 after the shared controller gates because the server provides
   neither a server-to-client stream nor transport sessions.
2. `McpController` runs `require_endpoint_enabled`, `verify_origin`,
   `authenticate_mcp_request`, and `verify_protocol_version` in that order before
   `#handle` parses JSON. It rejects malformed JSON, batches, invalid JSON-RPC
   bodies that are not objects or lack a nonblank method, envelopes whose `jsonrpc`
   member is not `"2.0"`, and unsupported transport versions; notifications receive
   an empty 202 response.
3. `Authenticator#authenticate` tries only administrator-enabled mechanisms, in
   the order OAuth2, API key, HTTP Basic, then session cookie. It returns an active
   Redmine `User`; OAuth also copies the token scopes to that user and retains them
   in the request authentication context.
4. `McpController#verify_protocol_version` validates a supplied
   `MCP-Protocol-Version` header. The SDK negotiates `initialize` requests and
   modern per-request envelopes. Supported transport revisions live in
   [`lib/redmine_mcp_plugin.rb`](lib/redmine_mcp_plugin.rb).
5. `Registry.all` is the explicit allowlist of tool classes: the built-in list
   plus classes other plugins name in `Registry.register`, which refuses at
   boot a class outside `Tools::Base`, a built-in tool name, or a permission
   without a declared OAuth scope tier. For a registered
   `tools/call`, the controller resolves every permission required by that
   invocation, including argument-dependent permissions. It rejects read-only
   and role denials with a plain HTTP 403, or an OAuth scope denial with the
   challenge composed by
   [`ScopeChallenge`](lib/redmine_mcp_plugin/scope_challenge.rb). Unknown tool
   names continue to the SDK.
6. The controller applies `Tools::Base.available_to?` before mounting tools on
   a request-local server.
7. [`McpServer`](lib/redmine_mcp_plugin/mcp_server.rb) configures the SDK's
   exception reporter and builds an `MCP::Server` with the filtered tools plus
   the authenticated user and authorization context. `MCP::Server#handle`
   handles `server/discover`, `initialize`, `tools/list`, `tools/call`, `ping`,
   JSON-RPC errors, negotiation, and schema validation.
8. `Tools::Base#run` repeats the write and permission gates after SDK argument
   validation as a defense-in-depth backstop, then calls the subclass's
   `#perform` method.
9. Each tool reads or writes through Redmine models. Tools use Redmine visibility
   APIs such as `Project.visible`, `Issue.visible`, `Principal.visible`,
   `WikiPage#visible?`, visible custom fields, and visible journals, together with
   `User#allowed_to?` where the operation requires a permission.

### Transport-free SDK seam

The plugin does not mount an SDK transport. Rails routing, HTTP status codes,
authentication, Origin checks, request-body parsing, transport-version headers,
and response rendering remain in `McpController`. After those gates, the
controller passes the parsed message directly to `MCP::Server#handle` and renders
the returned Hash. `McpServer.build` is therefore the transport-free composition
seam: it supplies server identity, the exception reporter, caller-visible tool
classes, the prompt set, the attachment resource template and its `resources/read`
handler, and the authenticated `server_context`, but no Rack, SSE, or session
adapter. Keep SDK-backed tools, prompts, and resources independent of Rails request
and response objects.

### Prompts

[`McpServer.build`](lib/redmine_mcp_plugin/mcp_server.rb) mounts the prompts from
[`Prompts.all`](lib/redmine_mcp_plugin/prompts.rb) and declares the `prompts`
capability. It does not declare the `completions` capability or install a
`completion/complete` handler because prompts do not offer argument completion.
`Prompts.all` reads the `redmine_mcp_prompts` table and `Prompts.build` creates one
transient [`Prompts::Base`](lib/redmine_mcp_plugin/prompts/base.rb) subclass per
row, so discovery follows the database and either seeded prompt can be renamed or
deleted. Each subclass renders its stored text for `prompts/get` with the caller's
argument substituted as inert data; it performs no Redmine access of its own, so
prompts carry no per-user discovery gate and the read tools their instructions
name stay independently authorized. Unlike a tool, a prompt therefore cannot widen
what its caller may see.

The table-creating migration writes the two seeded records from literals defined
inside the migration and carries over any text previously saved in the plugin
settings. It deliberately does not call `Prompts.defaults`, so later changes to
the runtime prompt classes cannot change a fresh install. The named subclasses
are not mounted directly; they provide the current built-in definitions for tests
and reference. Administrators add, rename, delete, and edit prompts, and edit the
server instructions, from the plugin settings' Prompts tab (tool descriptions have
their own tab, see the security invariants below); prompt bodies are trusted
administrator input. The
caller's request section is still generated by `Prompts.build` and placed at the
`{{request}}` marker, or appended when the marker is missing, so an edit changes
the instructions but not how the request is framed as data.

The request is serialized losslessly as one inert JSON string with no server-side
validation: the server never dereferences it, the seeded skills are read-only,
and every named read tool remains independently authorized. JSON string encoding
keeps newlines, markup delimiters, and command-like text inside the data boundary.
`qa_ticket_history_report` resolves
project/category/version/date scope conversationally, asks for a bound or a missing
date endpoint instead of rejecting the invocation, and proposes returned/reproved
statuses from `list_statuses` for the user to confirm. Its business-hour baseline
uses America/Sao_Paulo, Monday-Friday 09:00-12:00 and 13:00-18:00, excludes
weekends, does not account for holidays, and leaves an open issue's current-owner
interval ongoing and outside totals rather than synthesizing a cutoff.

### Resources and attachments

The server declares the `resources` capability for one resource type: the bytes
of a file attached to a visible issue. The capability is deliberately minimal --
no `subscribe`, no `listChanged` -- because attachment discovery is owned by
`get_issue`, not by resource enumeration. `resources/list` is an empty page and
`resources/templates/list` publishes the single dynamic template
`redmine://issues/{issue_id}/attachments/{attachment_id}`
([`Resources`](lib/redmine_mcp_plugin/resources.rb)). `get_issue` reports an
`attachments_count` in its normal shape and, when `include_attachments` is set,
returns one bounded page of attachment metadata (its own `attachments_offset`/
`attachments_limit`, the latter clamped by the result cap) rather than an unbounded
list. It surfaces the same URI per attachment as both metadata (`resource_uri`) and
a `resource_link` content block, so a client with a resource-selection UI picks the
bytes without the model restating the URI. The credential-free
`human_download_url` is only a manual browser fallback, never an advertised
client-fetchable resource.

Most clients never let the model read a resource on its own, so the read tool
[`get_attachment`](lib/redmine_mcp_plugin/tools/get_attachment.rb) also returns
attachment content, by attachment id, to the model directly; `get_issue` and
`get_wiki_page` list the ids with `include_attachments`. It serves the core
containers (issues, wiki pages, documents, projects, versions, news, and messages),
whose `Attachment#visible?` applies the container's own view permission through
`User#allowed_to?`, so OAuth scopes narrow it. Another plugin's container is
refused, because its visibility rule may ignore OAuth scopes. The tool's
`view_issues` permission with its `view_wiki_pages` alternative only decides who
sees the tool. Absent, invisible, unreadable, unattached, and non-core-container
attachments get the same error. PNG, JPEG, GIF, and WebP files, recognized by their
bytes rather than the stored type, return as an `image` block, up to 3.75 MiB so
the base64 stays within the 5 MiB per image that model APIs accept, and up to 8000
pixels on a side, read from the image header. UTF-8 text returns as a `text` block,
100,000 characters per call, paged by `offset`. The result carries no structured
content, so a client cannot pass the model the metadata without the content. Files
typed or named as HTML or SVG, and every other type, are refused with the
`human_download_url`. Nothing over the 5 MiB read cap is read.

[`McpServer.build`](lib/redmine_mcp_plugin/mcp_server.rb) mounts the template and
installs a `resources/read` handler that runs after authentication, so every read
resolves the issue through `Issue.visible`, re-checks `:view_issues` (OAuth scopes
included), confirms the attachment's container is exactly that issue, and applies
`Attachment#visible?`/`#readable?`. A URI is a name, not a capability: these
checks run on every read. Malformed, absent, invisible, unreadable, and
wrong-issue URIs all return the same `-32602`, so existence cannot be inferred;
unexpected I/O stays a sanitized internal error. One response is capped at 5 MiB
of raw bytes, checked against stored metadata and the file on disk before reading;
an over-cap but visible attachment returns the implementation-defined `-32001`
pointing at its `human_download_url`. Safe UTF-8 text returns as `text`;
everything else, including active formats such as HTML and SVG, returns as a
base64 `blob`. Reads use `ttlMs: 0` and `cacheScope: "private"` because
membership and attachment visibility can change. In OAuth mode `McpController`
offers a `view_issues` step-up before dispatch, mirroring the tool gate; the
challenged scope is request-level, so it discloses nothing about a specific
attachment.

### Error ownership

Errors retain one owner across the controller-to-SDK seam:

| Condition | Owner and wire result |
|---|---|
| Disabled endpoint, rejected Origin, or failed authentication | Controller HTTP error before MCP dispatch |
| Malformed JSON, a batch, an invalid JSON-RPC envelope, or an unsupported `MCP-Protocol-Version` header | Controller plus `JsonRpc`; HTTP 400 with the applicable JSON-RPC error |
| Unknown MCP method | SDK `MCP::Server#handle`; JSON-RPC method-not-found (`-32601`) |
| Registered tool denied by role or read-only mode | Controller; plain HTTP 403 with no scope challenge |
| Registered tool permitted by role but outside the OAuth token scope | Controller plus `ScopeChallenge`; HTTP 403 with an `insufficient_scope` challenge, or a plain 403 when sign-in would not request the missing scope |
| Unknown tool | SDK `MCP::Server#handle`; JSON-RPC invalid-params (`-32602`) with the tool-not-found shape |
| SDK input-schema rejection | SDK tool result with `isError: true`; the tool body does not run |
| Expected `ToolError` or `PermissionError` from an executing tool | `Tools::Base#run`; `MCP::Tool::Response` encoded as a result with `isError: true` |
| Unexpected exception from an executing tool | SDK internal error (`-32603`); `McpServer` reports details to the Redmine log and the response stays sanitized |

Do not recreate SDK-owned envelopes or codes in plugin code. `JsonRpc` is limited
to errors that must be returned before `MCP::Server#handle` can safely run and to
recognizing notifications at the HTTP boundary.

## Security invariants

These invariants span components and must remain true when any layer changes.

### Authentication precedes protocol execution

The controller rejects a disabled endpoint and a disallowed `Origin` before it
resolves credentials. It authenticates before protocol parsing and dispatch, so no
MCP method executes anonymously. The upload route is not an MCP method and is
covered by its own invariant below. Within `Authenticator`, only enabled modes are
attempted, in declared priority order. If a mode recognizes an explicit credential
and rejects it, authentication fails rather than trying a lower-priority mode.
`User.current` is set only from a successful result.

OAuth2, API-key, and HTTP Basic authentication require Redmine's REST API setting
to be enabled. Session authentication does not use that switch. If all plugin
authentication modes are disabled, authentication fails closed.

### Every supplied Origin is checked

`McpController#verify_origin` runs before authentication for every MCP request. An
absent `Origin` is accepted for non-browser clients. A supplied value must exactly
match the Redmine base URL or an entry in `Settings.allowed_origins`. This check is
also the cross-site request guard for optional session-cookie authentication,
whose Rails CSRF callback cannot protect token-oriented MCP requests.

### Read-only mode is enforced at discovery and execution

`Tools::Base.available_to?` removes write tools before the request-local server
is built while `Settings.read_only?` is true. The controller also rejects a
forced call to a registered write tool with a plain HTTP 403 before SDK dispatch.
`Tools::Base#run` independently refuses a write tool, so execution stays
protected if the controller gate is bypassed or the setting changes after server
construction. Read-only mode defaults on.

### OAuth scopes narrow Redmine permissions

`Authenticator#try_oauth2` assigns the access token's scopes through
`User#oauth_scope=`. Discovery evaluates a tool's declared permission with that
scope narrowing temporarily cleared, then restores the retained scopes, so
`tools/list` reflects the user's role and exposes role-permitted tools for OAuth
step-up. Step-up can only obtain a scope that a new sign-in requests, so
discovery hides a tool whose permission the token lacks and
`ScopeChallenge.initial_scopes` does not include
(`ScopeChallenge.obtainable?`). For a registered `tools/call`, the controller first checks the role-only
axis for every permission the invocation requires. A role denial returns a plain
403 because no token can overcome it. If the role permits the operation but
`User#allowed_to?` fails with the retained OAuth scopes, the controller returns
`403 insufficient_scope` containing the complete operation scope set. For a
write operation whose administrator has no role-based path, the actionable scope
is `admin`, rather than individual permissions that cannot activate Redmine's
administrator authority. An admin-only read operation returns a plain 403 because
the only actionable scope is write-tier `admin`, which a read step-up must never
request. The authoritative correlation map and challenge format live in
[`ScopeChallenge`](lib/redmine_mcp_plugin/scope_challenge.rb). Its same-tier rule
prevents a read challenge from introducing write authority. The client can union
the challenged scopes with its current grant, re-authorize, and retry. Not every
client does, so with read-only mode off the initial challenge and
protected-resource metadata already include the write scopes an administrator
selected (`Settings.sign_in_write_scopes`, offered from the write tools' scopes,
`set_notes_private` and `edit_own_issues`); only `admin` relies on step-up.
`view_private_notes` is a bootstrap read scope in both modes.

A tool may declare `permission_alternatives`, such as `update_issue`, where
`edit_own_issues` stands in for `edit_issues`. All three locks accept a required
permission when the user holds it or one of its alternatives, and a scope
challenge names the candidate the user's role actually grants, since a scope the
role lacks could never help. The tool body then applies the narrower rule, here
that the issue's author is the caller. A tool without alternatives behaves
exactly as before.

The sign-in request is an explicit selection, never derived from the registry.
Doorkeeper refuses an authorization request naming any scope the OAuth
application does not allow (`invalid_scope`), so a plugin update that silently
added a new write tool's scope would fail every sign-in through applications set
up for the previous request. Upgraded installs keep the previous five write
scopes until an administrator ticks more. Three rules keep the challenge within
that request: a role-grantable permission that the token lacks and sign-in would
not request gets a plain 403 rather than a challenge; a correlated write scope
joins a challenge only if it is selected; and discovery hides such tools, as
above. The settings page lists OAuth applications that lack a requested scope
(`OauthApplications.missing_scopes`).

Tool execution still uses `User#allowed_to?` with the restored scopes as a
backstop and therefore intersects Redmine role permissions with the token's
narrower grant.
Tools that require a project-scoped permission beyond a visible lookup call
`Tools::Base#authorize!` against the selected project. API-key, Basic, and
session modes have no additional OAuth scope narrowing.

### Permissions and record visibility are separate gates

A tool's declared and argument-dependent permissions control whether the
operation is available; Redmine visibility APIs control which records it can
observe. Both are required because visibility scopes honor Redmine roles but do
not apply a narrowed OAuth token, and a permission check alone does not filter
records. Record lookups start from a visible scope, and project-specific
operations additionally authorize against that project where required. Nested
data uses its own visibility API where Redmine provides one.

Invisible and nonexistent records must remain indistinguishable. Helpers such as
`Tools::Base#fetch_project` and tools such as `GetIssue` return the same not-found
wording for both cases, preventing existence probes.

### Attachment reads re-check authorization on every request

A `resource_uri` is a name, not a capability. `Resources.read` restarts
authorization from scratch on every `resources/read`: it resolves the issue
through `Issue.visible`, re-checks `:view_issues` (intersecting the OAuth token's
narrowed grant), confirms the attachment's container is exactly that issue, and
applies `Attachment#visible?`/`#readable?`. A malformed URI, an absent issue or
attachment, an invisible or unreadable attachment, and an attachment addressed
through the wrong issue all return the same `-32602`, so the surface cannot be
used to probe existence. The 5 MiB cap is checked against stored metadata and the
file on disk before any bytes are read, and its size-revealing `-32001` error is
emitted only after authorization has already permitted disclosure. Active formats
(HTML, SVG) are never returned as interpretable text. The controller's OAuth
step-up for this read challenges the request-level `:view_issues` scope only, so
it never depends on, or reveals, a specific attachment.

### An upload URL grants one pending upload and nothing else

A model cannot write a binary file out as a tool argument, so files arrive on a
second route. [`request_attachment_upload`](lib/redmine_mcp_plugin/tools/request_attachment_upload.rb)
issues a URL holding a Redmine `Token` of the action `mcp_upload`
([`Uploads`](lib/redmine_mcp_plugin/uploads.rb)), and the client posts the file to
[`McpUploadsController`](app/controllers/mcp_uploads_controller.rb) as multipart
form data. This is the one plugin route that executes without MCP authentication:
the client's HTTP tool has no access to the MCP connection's credential, so the
token in the path is the credential. What it grants is kept correspondingly small.

- The route rejects a disabled or read-only endpoint first, also for a URL issued
  earlier. It then deletes the token before deciding anything else, so a URL
  admits one request whatever its outcome, of two concurrent requests only the one
  whose delete removed the row continues, and a URL that reaches a log by being
  requested is already spent. Tokens expire after 15 minutes and a user holds at
  most 20.
- Unknown, expired, and used tokens, a user who is no longer active, and a user
  whose role no longer maps to core's `attachments#upload` permission all get the
  same 404.
- A successful request creates one `Attachment` without a container, authored by
  the token's user and validated by core (size limit, extension lists). That is
  what core's own `POST /uploads` gives the same user. The route attaches
  nothing and reads nothing.
- Attaching is a tool call through `McpController` and its three locks.
  `add_issue_attachment` and `add_wiki_page_attachment` re-check record
  visibility and the project permission with `User#allowed_to?`, so OAuth scopes
  narrow them, where core's `Issue#attachments_addable?` would read roles only.
  `Uploads.pending!` accepts only a pending attachment authored by the caller;
  core's `Attachment.find_by_token` alone would accept anyone's.

The upload request carries no OAuth token, so scopes cannot narrow it. That is
acceptable only because the pending attachment has no effect until a scoped tool
call attaches it. A new consumer of pending uploads must keep both properties:
authorize the attaching itself, and take the upload through `Uploads.pending!`.

### Discovery hides tools denied by policy

Only caller-visible tools are mounted on the request-local `MCP::Server`. The SDK
therefore omits role-denied and read-only-blocked tools from `tools/list`. A forced
call to a registered but unavailable tool is intercepted before SDK dispatch and
returns the same plain 403 for either role or read-only denial, without a scope
hint that would reveal a futile step-up path. An unregistered name remains owned
by the SDK and returns its tool-not-found JSON-RPC error.

### Edited tool descriptions cannot change what a tool accepts

Administrators can replace each tool's description and each parameter's
description from the plugin settings' Tools tab.
[`Tools::Base.to_h`](lib/redmine_mcp_plugin/tools/base.rb) substitutes them into
a copy of the `tools/list` entry only. Arguments are validated against
`input_schema_value`, which is never modified, so parameter names, types,
required parameters, bounds, and `additionalProperties: false` stay code-owned.

### Internal failures are safe for clients

`Tools::Base#run` converts permission failures and actionable `ToolError` failures
to tool results with `isError: true`. Unexpected exceptions propagate to the SDK,
which reports them through `McpServer` to the Redmine log while returning a
sanitized internal-error response. Exception messages from Rails, Active Record,
or the database must not cross that boundary.

## OAuth metadata and dynamic registration

[`McpMetadataController`](app/controllers/mcp_metadata_controller.rb) serves the
public protected-resource and authorization-server documents only when both the
MCP endpoint and OAuth mode are enabled. The protected-resource document
advertises only the minimal bootstrap scopes, while authorization-server
metadata derives the provider's supported scopes and PKCE support from the
host's Doorkeeper configuration. Scope enumeration failures fall back to the
bootstrap set. The controller advertises dynamic registration only when that
setting is enabled.

[`DynamicClientRegistration`](lib/redmine_mcp_plugin/dynamic_client_registration.rb)
loads `doorkeeper-openid_connect` during route drawing, avoiding the gem's early
controller binding. It exposes only the gem's registration controller and admits
public clients whose redirect URIs are all HTTPS or loopback. Its gate requires the
endpoint, OAuth mode, and dynamic registration setting to be enabled. Because the
lazy load happens after production eager-loads the access grant model, it also
attaches the gem's `openid_request` association to that model explicitly; the
token endpoint fails without it.

The plugin migration
[`CreateDoorkeeperOpenidConnectTables`](db/migrate/20261007120000_create_doorkeeper_openid_connect_tables.rb)
adds the host-database structures required by that integration. It runs through
Redmine's plugin migration task and does not create a plugin-owned database.

## Loading and tests

Redmine adds `lib/` to the main Zeitwerk loader. Each path under
`lib/redmine_mcp_plugin/` defines its matching constant; explicit tool exposure is
still controlled separately by `Registry.all`. Bundler eagerly requires the
external `mcp` gem so `MCP::Server` and `MCP::Tool` exist before plugin eager
loading. The other external-gem exception is `doorkeeper-openid_connect`, which is
declared with `require: false` and loaded lazily during dynamic route setup. These
opposite loading contracts are documented in [`PluginGemfile`](PluginGemfile).

Tests run inside Redmine's test application. Unit tests cover SDK server setup,
tool-base policy, settings, limits, prompt records, and dynamic-registration
policy. Functional tests cover the HTTP gates, protocol responses, prompt
administration, tool visibility, error mapping, and record visibility.
Integration tests exercise registration and the OAuth authorization flow against
Redmine routes, models, fixtures, and database. Commands and host-checkout
requirements are defined in the repository [coding agent guide](AGENTS.md).
