# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

class McpControllerTest < Redmine::ControllerTest
  tests McpController
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :projects_trackers, :enumerations, :enabled_modules

  # The bootstrap challenge advertises OAUTH_BOOTSTRAP_SCOPES: the three core read
  # scopes, the two read satellites (watchers, time entries) that ticket 07 folds
  # into bootstrap, and view_private_notes. No write scope.
  OAUTH_CHALLENGE =
    'Bearer realm="Redmine", resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
    'scope="view_issues view_project view_wiki_pages view_issue_watchers view_time_entries view_private_notes"'

  def setup
    Setting.rest_api_enabled = '1'
    enable_mcp('enabled' => '1')
    User.current = nil
  end

  def teardown
    Setting.clear_cache
    User.current = nil
  end

  def enable_mcp(overrides = {})
    Setting.plugin_redmine_mcp_plugin =
      RedmineMcpPlugin::Settings::DEFAULTS.merge('enabled' => '1').merge(overrides)
    Setting.clear_cache
  end

  def rpc(method, params = nil, id: 1)
    body = { jsonrpc: '2.0', id: id, method: method }
    body[:params] = params if params
    body.to_json
  end

  def post_mcp(payload, headers = {})
    @request.headers.merge!(
      'Authorization' => nil,
      'X-Redmine-API-Key' => nil,
      'Origin' => nil
    )
    @request.headers.merge!(headers)
    post :handle, body: payload
  end

  def json_body
    JSON.parse(response.body)
  end

  def api_key_headers(user)
    { 'X-Redmine-API-Key' => user.api_key }
  end

  def oauth_headers(user, scopes:)
    application = Doorkeeper::Application.create!(
      name: 'MCP controller test', redirect_uri: 'https://client.example/callback', scopes: scopes
    )
    token = Doorkeeper::AccessToken.create!(
      application_id: application.id, resource_owner_id: user.id, scopes: scopes, expires_in: 7200
    )
    { 'Authorization' => "Bearer #{token.plaintext_token}" }
  end

  def test_endpoint_is_off_until_enabled
    enable_mcp('enabled' => '0')
    post_mcp rpc('tools/list'), api_key_headers(User.find(2))
    assert_response :forbidden
  end

  def test_unauthenticated_request_is_rejected
    post_mcp rpc('tools/list')

    assert_response :unauthorized
    assert_equal OAUTH_CHALLENGE, response.headers['WWW-Authenticate']
  end

  def test_invalid_oauth_token_challenge_includes_minimal_bootstrap_scopes
    post_mcp rpc('tools/list'), 'Authorization' => 'Bearer invalid-token'

    assert_response :unauthorized
    assert_equal OAUTH_CHALLENGE, response.headers['WWW-Authenticate']
  end

  def test_write_mode_challenge_includes_write_tool_scopes
    enable_mcp('read_only' => '0')
    post_mcp rpc('tools/list')

    assert_response :unauthorized
    assert_equal 'view_issues view_project view_wiki_pages view_issue_watchers view_time_entries view_private_notes ' \
                 'add_issues add_issue_notes manage_versions edit_wiki_pages set_notes_private',
                 response.headers['WWW-Authenticate'][/scope="([^"]*)"/, 1]
  end

  def test_invalid_api_key_is_rejected
    post_mcp rpc('tools/list'), 'X-Redmine-API-Key' => 'nonsense'
    assert_response :unauthorized
  end

  def test_disabled_api_key_mode_rejects_a_valid_key
    enable_mcp('auth_api_key' => '0', 'auth_oauth2' => '0', 'auth_basic' => '0', 'auth_session' => '0')
    post_mcp rpc('tools/list'), api_key_headers(User.find(2))
    assert_response :service_unavailable
  end

  def test_api_key_mode_requires_rest_api_enabled
    Setting.rest_api_enabled = '0'
    post_mcp rpc('tools/list'), api_key_headers(User.find(2))
    assert_response :unauthorized
  end

  def test_malformed_json_is_a_parse_error
    post_mcp '{not json', api_key_headers(User.find(2))
    assert_response :bad_request
    assert_equal RedmineMcpPlugin::JsonRpc::PARSE_ERROR, json_body['error']['code']
  end

  def test_authentication_precedes_json_rpc_parsing
    post_mcp '{not json'

    assert_response :unauthorized
    assert_equal 'Authentication failed', json_body['error']
  end

  def test_batches_are_refused
    post_mcp [{ jsonrpc: '2.0', id: 1, method: 'tools/list' }].to_json, api_key_headers(User.find(2))
    assert_response :bad_request
    assert_equal RedmineMcpPlugin::JsonRpc::INVALID_REQUEST, json_body['error']['code']
  end

  def test_notification_gets_202_with_no_body
    post_mcp({ jsonrpc: '2.0', method: 'notifications/initialized' }.to_json, api_key_headers(User.find(2)))
    assert_response :accepted
    assert response.body.blank?
  end

  def test_unsupported_protocol_version_is_a_400
    post_mcp rpc('tools/list'), api_key_headers(User.find(2)).merge('MCP-Protocol-Version' => '1999-01-01')
    assert_response :bad_request
    assert_equal RedmineMcpPlugin::JsonRpc::UNSUPPORTED_PROTOCOL_VERSION, json_body['error']['code']
  end

  def test_get_returns_405_because_there_is_no_stream
    @request.headers.merge!(api_key_headers(User.find(2)))
    get :stream
    assert_response :method_not_allowed
  end

  def test_unknown_method_is_method_not_found
    post_mcp rpc('nonsense/method'), api_key_headers(User.find(2))
    assert_equal JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, json_body['error']['code']
  end

  def test_foreign_origin_is_rejected
    post_mcp rpc('tools/list'), api_key_headers(User.find(2)).merge('Origin' => 'https://evil.example')
    assert_response :forbidden
  end

  def test_foreign_origin_is_rejected_before_authentication
    post_mcp rpc('tools/list'), 'Origin' => 'https://evil.example'

    assert_response :forbidden
    assert_equal 'Origin not allowed', json_body['error']
  end

  def test_configured_origin_is_allowed
    enable_mcp('allowed_origins' => 'https://friend.example')
    post_mcp rpc('tools/list'), api_key_headers(User.find(2)).merge('Origin' => 'https://friend.example')
    assert_response :success
  end

  def test_absent_origin_is_allowed
    post_mcp rpc('tools/list'), api_key_headers(User.find(2))
    assert_response :success
  end

  def test_server_discover_advertises_versions
    post_mcp rpc('server/discover'), api_key_headers(User.find(2))
    assert_response :success
    assert_equal ['2026-07-28'], json_body['result']['supportedVersions']
  end

  def test_initialize_echoes_supported_handshake_version
    post_mcp rpc('initialize', initialize_params('2025-06-18')), api_key_headers(User.find(2))
    assert_equal '2025-06-18', json_body['result']['protocolVersion']
  end

  def test_initialize_counteroffers_a_handshake_version_for_a_modern_version
    post_mcp rpc('initialize', initialize_params('2026-07-28')), api_key_headers(User.find(2))

    assert_equal '2025-11-25', json_body['result']['protocolVersion']
  end

  def test_server_protocol_state_is_isolated_per_request
    headers = api_key_headers(User.find(2))
    payload = rpc('initialize', initialize_params('2025-11-25'))

    2.times do
      post_mcp payload, headers
      assert_equal '2025-11-25', json_body.dig('result', 'protocolVersion')
    end
  end

  def test_legacy_tools_list_has_no_modern_result_or_cache_metadata
    post_mcp rpc('tools/list'), api_key_headers(User.find(2))
    result = json_body['result']

    assert_not result.key?('resultType')
    assert_not result.key?('_meta')
    assert_not result.key?('cacheScope')
    assert_not result.key?('ttlMs')
  end

  def test_write_tools_are_hidden_in_read_only_mode
    post_mcp rpc('tools/list'), api_key_headers(User.find(1))
    names = json_body['result']['tools'].pluck('name')
    assert_not_includes names, 'create_issue'
    assert_includes names, 'search_issues'
  end

  def test_write_tool_call_is_refused_in_read_only_mode
    post_mcp rpc('tools/call', { 'name' => 'create_issue',
                                 'arguments' => { 'project' => 'ecookbook', 'subject' => 'x' } }),
             oauth_headers(User.find(2), scopes: 'view_issues')
    assert_response :forbidden
    assert_nil response.headers['WWW-Authenticate']
  end

  def test_unknown_tool_remains_an_sdk_not_found_error
    post_mcp rpc('tools/call', { 'name' => 'not_registered', 'arguments' => {} }),
             api_key_headers(User.find(1))

    assert_equal(-32_602, json_body.dig('error', 'code'))
    assert_equal 'Invalid params', json_body.dig('error', 'message')
    assert_equal 'Tool not found: not_registered', json_body.dig('error', 'data')
  end

  def test_write_tools_appear_when_read_only_is_off
    enable_mcp('read_only' => '0')
    post_mcp rpc('tools/list'), api_key_headers(User.find(1))
    assert_includes json_body['result']['tools'].pluck('name'), 'create_issue'
  end

  def test_whoami_reports_the_authenticated_user
    post_mcp rpc('tools/call', { 'name' => 'whoami' }), api_key_headers(User.find(2))
    payload = json_body['result']['structuredContent']
    assert_equal 2, payload['id']
    assert_equal 'api_key', payload['authentication_mode']
    assert_nil payload['oauth_scopes']
  end

  def test_oauth_scope_does_not_hide_tools_permitted_by_the_users_role
    user = User.find(2)

    post_mcp rpc('tools/list'), api_key_headers(user)
    api_key_tools = json_body['result']['tools'].pluck('name')
    assert_includes api_key_tools, 'list_projects'
    assert_includes api_key_tools, 'search_issues'

    oauth = oauth_headers(user, scopes: 'view_issues')
    post_mcp rpc('tools/list'), oauth
    oauth_tools = json_body['result']['tools'].pluck('name')
    assert_includes oauth_tools, 'whoami'
    assert_includes oauth_tools, 'list_users'
    assert_includes oauth_tools, 'list_enumerations'
    assert_includes oauth_tools, 'list_projects'
    assert_includes oauth_tools, 'search_issues'

    post_mcp rpc('tools/call', { 'name' => 'search_issues' }), oauth
    assert_not json_body.dig('result', 'isError')
  end

  def test_read_scope_challenge_never_includes_write_scopes
    oauth = oauth_headers(User.find(2), scopes: 'view_issues')

    post_mcp rpc('tools/call', { 'name' => 'list_projects' }), oauth

    assert_response :forbidden
    # view_project correlates one hop to its same-tier reads; the challenge stays
    # entirely within the read tier and never introduces a write scope.
    assert_equal(
      'Bearer error="insufficient_scope", scope="view_project view_issues view_wiki_pages", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )
  end

  def test_issue_creation_challenge_includes_all_same_tier_correlated_scopes
    enable_mcp('read_only' => '0')
    oauth = oauth_headers(User.find(2), scopes: 'view_issues')

    post_mcp rpc('tools/call', { 'name' => 'create_issue',
                                 'arguments' => { 'project' => 'ecookbook', 'subject' => 'x' } }), oauth

    assert_response :forbidden
    assert_equal(
      'Bearer error="insufficient_scope", scope="add_issues add_issue_notes", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )
  end

  def test_issue_update_challenge_requests_the_edit_issues_scope
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[edit_issues])
    oauth = oauth_headers(User.find(2), scopes: 'view_issues')

    post_mcp rpc('tools/call', { 'name' => 'update_issue',
                                 'arguments' => { 'issue_id' => 1, 'subject' => 'x' } }), oauth

    assert_response :forbidden
    assert_equal(
      'Bearer error="insufficient_scope", scope="edit_issues", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )
  end

  # Core sets or removes a parent only with manage_subtasks, so a parent
  # argument is challenged before the edit runs, together with edit_issues.
  def test_issue_update_with_a_parent_challenges_for_manage_subtasks
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[edit_issues manage_subtasks])
    issue = Issue.find(1)
    call = rpc('tools/call', { 'name' => 'update_issue',
                               'arguments' => { 'issue_id' => issue.id, 'parent_issue_id' => 2 } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues edit_issues')

    assert_response :forbidden
    assert_equal(
      'Bearer error="insufficient_scope", scope="edit_issues manage_subtasks", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )
    assert_nil issue.reload.parent_id

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues edit_issues manage_subtasks')
    assert_not json_body.dig('result', 'isError'), json_body.dig('result', 'content', 0, 'text')
    assert_equal 2, issue.reload.parent_id
  end

  # Removing a parent needs the same permission as setting one.
  def test_issue_update_removing_a_parent_challenges_for_manage_subtasks
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[edit_issues manage_subtasks])
    issue = Issue.find(1)
    issue.update!(parent_issue_id: 2)
    call = rpc('tools/call', { 'name' => 'update_issue',
                               'arguments' => { 'issue_id' => issue.id, 'parent_issue_id' => nil } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues edit_issues')

    assert_response :forbidden
    assert_match(/scope="edit_issues manage_subtasks"/, response.headers['WWW-Authenticate'])
    assert_equal 2, issue.reload.parent_id
  end

  # manage_subtasks is offered but not ticked by default: until an
  # administrator ticks it, signing in again would not request it, so a parent
  # change is a plain forbidden with nothing for the client to union.
  def test_issue_update_with_a_parent_is_not_challenged_unless_manage_subtasks_is_ticked
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[edit_issues])
    issue = Issue.find(1)

    post_mcp rpc('tools/call', { 'name' => 'update_issue',
                                 'arguments' => { 'issue_id' => issue.id, 'parent_issue_id' => 2 } }),
             oauth_headers(User.find(2), scopes: 'view_issues edit_issues')

    assert_response :forbidden
    assert_nil response.headers['WWW-Authenticate']
    assert_nil issue.reload.parent_id
  end

  # A broader token cannot overcome roles without manage_subtasks, so a parent
  # change is refused without a scope hint, like any other role denial. The
  # gate checks roles across projects; a role that lacks it only on the issue's
  # project is refused by the tool body instead.
  def test_issue_update_with_a_parent_is_forbidden_when_no_role_grants_manage_subtasks
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[edit_issues manage_subtasks])
    Role.find_each { |role| role.remove_permission!(:manage_subtasks) }
    issue = Issue.find(1)

    post_mcp rpc('tools/call', { 'name' => 'update_issue',
                                 'arguments' => { 'issue_id' => issue.id, 'parent_issue_id' => 2 } }),
             oauth_headers(User.find(2), scopes: 'view_issues edit_issues manage_subtasks')

    assert_response :forbidden
    assert_nil response.headers['WWW-Authenticate']
    assert_nil issue.reload.parent_id
  end

  def test_issue_creation_with_a_parent_challenges_for_manage_subtasks
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[add_issues manage_subtasks])
    call = rpc('tools/call', { 'name' => 'create_issue',
                               'arguments' => { 'project' => 'ecookbook', 'subject' => 'MCP subtask',
                                                'parent_issue_id' => 2 } })

    assert_no_difference -> { Issue.count } do
      post_mcp call, oauth_headers(User.find(2), scopes: 'view_project view_issues add_issues')
    end
    assert_response :forbidden
    assert_match(/scope="add_issues manage_subtasks"/, response.headers['WWW-Authenticate'])

    with_settings(notified_events: []) do
      post_mcp call, oauth_headers(User.find(2), scopes: 'view_project view_issues add_issues manage_subtasks')
    end
    assert_not json_body.dig('result', 'isError'), json_body.dig('result', 'content', 0, 'text')
    assert_equal 2, Issue.find_by(subject: 'MCP subtask').parent_id
  end

  # An upgrade that registers log_time must not change what clients request at
  # sign-in: OAuth applications configured for the old set would refuse every
  # sign-in with invalid_scope. Until an administrator ticks log_time, tokens
  # without it neither see the tool nor get a step-up they cannot satisfy.
  def test_unselected_write_scope_is_not_requested_offered_or_challenged
    enable_mcp('read_only' => '0')
    post_mcp rpc('tools/list')
    assert_not_includes response.headers['WWW-Authenticate'][/scope="([^"]*)"/, 1].split, 'log_time'

    oauth = oauth_headers(User.find(2), scopes: 'view_issues view_project add_issues')
    post_mcp rpc('tools/list'), oauth
    names = json_body['result']['tools'].pluck('name')
    assert_not_includes names, 'log_time'
    assert_includes names, 'create_issue'

    post_mcp rpc('tools/call', { 'name' => 'log_time', 'arguments' => { 'issue_id' => 1, 'hours' => 1 } }), oauth
    assert_response :forbidden
    assert_nil response.headers['WWW-Authenticate']
  end

  # A token that already carries the scope keeps the tool even when sign-in no
  # longer requests it, so unticking a scope never breaks an existing grant.
  def test_token_with_an_unselected_write_scope_still_sees_and_uses_it
    enable_mcp('read_only' => '0')
    oauth = oauth_headers(User.find(2), scopes: 'view_issues log_time')

    post_mcp rpc('tools/list'), oauth
    assert_includes json_body['result']['tools'].pluck('name'), 'log_time'

    assert_difference -> { TimeEntry.count }, 1 do
      post_mcp rpc('tools/call', { 'name' => 'log_time', 'arguments' => { 'issue_id' => 1, 'hours' => 1 } }), oauth
    end
    assert_not json_body.dig('result', 'isError')
  end

  def test_time_logging_challenge_requests_the_log_time_scope_once_selected
    enable_mcp('read_only' => '0',
               'sign_in_write_scopes' => RedmineMcpPlugin::Settings::DEFAULTS['sign_in_write_scopes'] + %w[log_time])
    post_mcp rpc('tools/list')
    assert_includes response.headers['WWW-Authenticate'][/scope="([^"]*)"/, 1].split, 'log_time'

    oauth = oauth_headers(User.find(2), scopes: 'view_issues')
    post_mcp rpc('tools/list'), oauth
    assert_includes json_body['result']['tools'].pluck('name'), 'log_time'

    post_mcp rpc('tools/call', { 'name' => 'log_time',
                                 'arguments' => { 'issue_id' => 1, 'hours' => 1 } }), oauth

    assert_response :forbidden
    assert_equal(
      'Bearer error="insufficient_scope", scope="log_time", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )
  end

  def test_private_issue_note_challenge_includes_every_required_scope
    enable_mcp('read_only' => '0')
    oauth = oauth_headers(User.find(2), scopes: 'add_issue_notes')

    post_mcp rpc('tools/call', { 'name' => 'add_issue_note',
                                 'arguments' => { 'issue_id' => 1, 'notes' => 'Private', 'private' => true } }), oauth

    assert_response :forbidden
    assert_equal(
      'Bearer error="insufficient_scope", scope="add_issue_notes set_notes_private", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )
  end

  # A token issued in read-only mode carries only read scopes and can never
  # gain add_issues by signing in again, so the custom field lookup, which
  # needs add_issues, is not offered to it. A token that has add_issues (one
  # issued while writes were on) keeps it.
  def test_list_issue_custom_fields_follows_the_add_issues_scope_in_read_only_mode
    read_token = oauth_headers(User.find(2), scopes: 'view_issues view_project')
    post_mcp rpc('tools/list'), read_token
    assert_not_includes json_body['result']['tools'].pluck('name'), 'list_issue_custom_fields'

    write_token = oauth_headers(User.find(2), scopes: 'view_issues view_project add_issues')
    post_mcp rpc('tools/list'), write_token
    assert_includes json_body['result']['tools'].pluck('name'), 'list_issue_custom_fields'

    post_mcp rpc('tools/call', { 'name' => 'list_issue_custom_fields', 'arguments' => { 'project' => 'ecookbook' } }),
             write_token
    assert_response :success
    assert_not json_body.dig('result', 'isError')
    assert_equal 'ecookbook', json_body['result']['structuredContent']['project_identifier']
  end

  # With writes on, sign-in requests add_issues, so the tool stays listed for a
  # token without it, and a call is refused as a tool error rather than a 500
  # from a read challenge for a write scope.
  def test_list_issue_custom_fields_without_add_issues_scope_is_a_tool_error
    enable_mcp('read_only' => '0')
    oauth = oauth_headers(User.find(2), scopes: 'view_issues view_project')

    post_mcp rpc('tools/list'), oauth
    assert_includes json_body['result']['tools'].pluck('name'), 'list_issue_custom_fields'

    post_mcp rpc('tools/call', { 'name' => 'list_issue_custom_fields', 'arguments' => { 'project' => 'ecookbook' } }),
             oauth
    assert_response :success
    assert json_body['result']['isError']
    assert_match(/permission/i, json_body['result']['content'].first['text'])
  end

  def test_oauth_administrator_without_a_grantable_role_is_challenged_for_admin
    enable_mcp('read_only' => '0')
    administrator = User.find(4)
    administrator.update_columns(admin: true)
    assert_not administrator.roles.any? { |role| role.allowed_to?(:set_notes_private) }
    assert_not administrator.builtin_role.allowed_to?(:set_notes_private)

    post_mcp rpc('tools/call', { 'name' => 'add_issue_note',
                                 'arguments' => { 'issue_id' => 1, 'notes' => 'Private', 'private' => true } }),
             oauth_headers(administrator, scopes: 'view_issues')

    assert_response :forbidden
    assert_equal(
      'Bearer error="insufficient_scope", scope="admin", ' \
      'resource_metadata="http://test.host/.well-known/oauth-protected-resource/mcp", ' \
      'error_description="The access token lacks the scope required for this operation"',
      response.headers['WWW-Authenticate']
    )

    post_mcp rpc('tools/call', { 'name' => 'add_issue_note',
                                 'arguments' => { 'issue_id' => 1, 'notes' => 'Authorized', 'private' => true } }),
             oauth_headers(administrator, scopes: 'admin')
    assert_response :success
    assert_not json_body.dig('result', 'isError')
  end

  def test_admin_only_read_authorization_does_not_challenge_for_write_tier_admin
    Role.non_member.remove_permission!(:view_wiki_pages)
    administrator = User.find(4)
    administrator.update_columns(admin: true)
    assert_not administrator.roles.any? { |role| role.allowed_to?(:view_wiki_pages) }

    post_mcp rpc('tools/call', { 'name' => 'list_wiki_pages' }),
             oauth_headers(administrator, scopes: 'view_issues')

    assert_response :forbidden
    assert_nil response.headers['WWW-Authenticate']
  end

  def test_oauth_scope_does_not_expose_tools_denied_by_the_users_role
    Role.non_member.remove_permission!(:view_wiki_pages)
    oauth = oauth_headers(User.find(7), scopes: 'view_wiki_pages')

    post_mcp rpc('tools/list'), oauth
    assert_not_includes json_body['result']['tools'].pluck('name'), 'list_wiki_pages'

    post_mcp rpc('tools/call', { 'name' => 'list_wiki_pages' }), oauth
    assert_response :forbidden
    assert_nil response.headers['WWW-Authenticate']
  end

  def test_permissionless_tools_need_no_oauth_scope
    post_mcp rpc('tools/list'), oauth_headers(User.find(2), scopes: '')

    names = json_body['result']['tools'].pluck('name')
    assert_includes names, 'whoami'
    assert_includes names, 'list_users'
    assert_includes names, 'list_enumerations'
  end

  def test_sdk_schema_failure_is_an_error_tool_result
    post_mcp rpc('tools/call', { 'name' => 'get_project', 'arguments' => {} }),
             api_key_headers(User.find(2))

    assert json_body.dig('result', 'isError')
    assert_equal 'Missing required arguments: project', json_body.dig('result', 'content', 0, 'text')
  end

  def test_unexpected_tool_exception_does_not_leak_internal_details
    secret = 'private-database-detail-/var/redmine'
    Issue.stubs(:visible).raises(StandardError, secret)

    post_mcp rpc('tools/call', { 'name' => 'get_issue', 'arguments' => { 'issue_id' => 1 } }),
             api_key_headers(User.find(2))

    assert_equal(-32_603, json_body.dig('error', 'code'))
    assert_equal 'Internal error', json_body.dig('error', 'message')
    assert_equal 'Internal error calling tool get_issue', json_body.dig('error', 'data')
    assert_not_includes response.body, secret
  end

  def test_control_characters_are_not_rejected_at_the_mcp_boundary
    post_mcp rpc('tools/call', { 'name' => 'search_issues', 'arguments' => { 'query' => "a\u0007b" } }),
             api_key_headers(User.find(2))

    assert_not json_body.dig('result', 'isError')
  end

  # Keep invisible and nonexistent issues indistinguishable to prevent record
  # existence from leaking through error text.
  def test_invisible_issue_is_reported_as_not_found
    issue = Issue.find(4)
    issue.update_columns(is_private: true)
    post_mcp rpc('tools/call', { 'name' => 'get_issue', 'arguments' => { 'issue_id' => issue.id } }),
             api_key_headers(User.find(7))
    assert_response :success
    assert json_body['result']['isError']
    assert_match(/No visible issue/, json_body['result']['content'].first['text'])
  end

  def test_search_issues_only_returns_visible_rows
    user = User.find(7)
    post_mcp rpc('tools/call', { 'name' => 'search_issues', 'arguments' => { 'status' => 'all' } }),
             api_key_headers(user)
    returned = json_body['result']['structuredContent']['issues'].pluck('id')
    assert_equal returned.sort, Issue.visible(user).where(id: returned).pluck(:id).sort
    assert Issue.count > returned.size, 'fixture set should be larger than what one user can see'
  end

  # People come back as typed identities, the same shape get_issue uses.
  def test_search_issues_returns_people_as_typed_identities
    post_mcp rpc('tools/call', { 'name' => 'search_issues', 'arguments' => { 'status' => 'all' } }),
             api_key_headers(User.find(2))

    row = json_body['result']['structuredContent']['issues'].find { |issue| issue['id'] == 2 }
    assert_equal({ 'id' => 2, 'name' => User.find(2).name, 'type' => 'User' }, row['author'])
    assert_equal({ 'id' => 3, 'name' => User.find(3).name, 'type' => 'User' }, row['assigned_to'])
  end

  def test_list_users_respects_users_visibility
    user = User.find(7)
    post_mcp rpc('tools/call', { 'name' => 'list_users' }), api_key_headers(user)
    total = json_body['result']['structuredContent']['total_count']
    assert_equal Principal.visible(user).where(type: 'User').active.count, total
  end

  # Journal.visible grants private notes from roles alone; the token's
  # view_private_notes scope must narrow it as core's issue page does.
  def test_get_issue_hides_others_private_notes_from_a_token_without_view_private_notes
    Role.find(1).add_permission!(:view_private_notes)
    issue = Issue.find(1)
    others = Journal.create!(journalized: issue, user: User.find(3), notes: 'Private by other', private_notes: true)
    own = Journal.create!(journalized: issue, user: User.find(2), notes: 'Private by self', private_notes: true)
    call = rpc('tools/call', { 'name' => 'get_issue', 'arguments' => { 'issue_id' => issue.id } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues view_project')
    ids = json_body['result']['structuredContent']['journals'].pluck('id')
    assert_not_includes ids, others.id
    assert_includes ids, own.id

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues view_project view_private_notes')
    assert_includes json_body['result']['structuredContent']['journals'].pluck('id'), others.id
  end

  def test_search_issues_notes_skip_others_private_notes_for_a_token_without_view_private_notes
    Role.find(1).add_permission!(:view_private_notes)
    Journal.create!(journalized: Issue.find(1), user: User.find(3), notes: 'Needle in a private note',
                    private_notes: true)
    call = rpc('tools/call', { 'name' => 'search_issues',
                               'arguments' => { 'query' => 'needle in a private', 'search_notes' => true } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues view_project')
    assert_not_includes json_body['result']['structuredContent']['issues'].pluck('id'), 1

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues view_project view_private_notes')
    assert_includes json_body['result']['structuredContent']['issues'].pluck('id'), 1
  end

  # Issue.visible ignores OAuth scopes, so add_issue_note must not let a token
  # without view_issues write to an issue it could not read.
  def test_add_issue_note_refuses_a_token_without_view_issues
    enable_mcp('read_only' => '0')
    issue = Issue.find(1)
    call = rpc('tools/call', { 'name' => 'add_issue_note', 'arguments' => { 'issue_id' => issue.id, 'notes' => 'Hi' } })

    assert_no_difference -> { issue.journals.count } do
      post_mcp call, oauth_headers(User.find(2), scopes: 'add_issue_notes')
    end
    assert_response :success
    assert json_body['result']['isError']
    assert_match(/No visible issue/, json_body['result']['content'].first['text'])

    assert_difference -> { issue.journals.count }, 1 do
      post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues add_issue_notes')
    end
    assert_not json_body.dig('result', 'isError')
  end

  # Issue.visible ignores OAuth scopes, so log_time must not let a token
  # without view_issues log time on an issue it could not read.
  def test_log_time_refuses_a_token_without_view_issues
    enable_mcp('read_only' => '0')
    issue = Issue.find(1)
    call = rpc('tools/call', { 'name' => 'log_time', 'arguments' => { 'issue_id' => issue.id, 'hours' => 1 } })

    assert_no_difference -> { TimeEntry.where(issue_id: issue.id).count } do
      post_mcp call, oauth_headers(User.find(2), scopes: 'log_time')
    end
    assert_response :success
    assert json_body['result']['isError']
    assert_match(/No visible issue/, json_body['result']['content'].first['text'])

    assert_difference -> { TimeEntry.where(issue_id: issue.id).count }, 1 do
      post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues log_time')
    end
    assert_not json_body.dig('result', 'isError')
  end

  # Issue.visible ignores OAuth scopes, so update_issue must not let a token
  # without view_issues edit an issue it could not read.
  def test_update_issue_refuses_a_token_without_view_issues
    enable_mcp('read_only' => '0')
    issue = Issue.find(1)
    original = issue.subject
    call = rpc('tools/call', { 'name' => 'update_issue',
                               'arguments' => { 'issue_id' => issue.id, 'subject' => 'MCP scoped edit' } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'edit_issues')
    assert_response :success
    assert json_body['result']['isError']
    assert_match(/No visible issue/, json_body['result']['content'].first['text'])
    assert_equal original, issue.reload.subject

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues edit_issues')
    assert_not json_body.dig('result', 'isError')
    assert_equal 'MCP scoped edit', issue.reload.subject
  end

  # A role that grants only edit_own_issues must be challenged for that scope:
  # an edit_issues scope could never help it. The built-in Non member role
  # also grants edit_issues in the fixtures, so it loses it too.
  def test_update_issue_challenges_for_edit_own_issues_when_the_role_grants_only_that
    enable_mcp('read_only' => '0', 'sign_in_write_scopes' => %w[edit_own_issues])
    Role.find(2).remove_permission!(:edit_issues)
    Role.find(4).remove_permission!(:edit_issues)
    Role.find(2).add_permission!(:edit_own_issues)
    developer = User.find(3)
    issue = Issue.find(3)
    issue.update_column(:author_id, developer.id)
    call = rpc('tools/call', { 'name' => 'update_issue',
                               'arguments' => { 'issue_id' => issue.id, 'subject' => 'Own scoped edit' } })

    post_mcp call, oauth_headers(developer, scopes: 'view_issues view_project')
    assert_response :forbidden
    assert_includes response.headers['WWW-Authenticate'], 'scope="edit_own_issues"'

    post_mcp call, oauth_headers(developer, scopes: 'view_issues view_project edit_own_issues')
    assert_response :success
    assert_not json_body.dig('result', 'isError')
    assert_equal 'Own scoped edit', issue.reload.subject
  end

  # list_time_entries declares view_time_entries, so a token without the scope
  # is challenged by the HTTP gate before the tool body runs.
  def test_list_time_entries_challenges_for_view_time_entries
    call = rpc('tools/call', { 'name' => 'list_time_entries',
                               'arguments' => { 'project' => 'ecookbook' } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_project')
    assert_response :forbidden
    assert_includes response.headers['WWW-Authenticate'], 'scope="view_time_entries'

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_project view_time_entries')
    assert_response :success
    assert_not json_body.dig('result', 'isError')
  end

  # list_time_entry_fields declares no permission, so the issue lookup is the
  # only gate keeping a token without view_issues from learning which project
  # an issue belongs to.
  def test_list_time_entry_fields_refuses_an_issue_the_token_cannot_view
    call = rpc('tools/call', { 'name' => 'list_time_entry_fields', 'arguments' => { 'issue_id' => 1 } })

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_project')
    assert_response :success
    assert json_body['result']['isError']
    assert_match(/No visible issue/, json_body['result']['content'].first['text'])

    post_mcp call, oauth_headers(User.find(2), scopes: 'view_issues view_project')
    assert_not json_body.dig('result', 'isError')
    assert_equal 1, json_body['result']['structuredContent']['issue_id']
  end

  private

  def initialize_params(version)
    {
      'protocolVersion' => version,
      'capabilities' => {},
      'clientInfo' => { 'name' => 'controller-test', 'version' => '1.0.0' }
    }
  end
end
