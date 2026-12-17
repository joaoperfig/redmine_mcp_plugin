# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers the upload flow across both endpoints: request_attachment_upload
# issues a single-use URL, the file is posted to it without MCP credentials,
# and add_issue_attachment or add_wiki_page_attachment attaches the pending
# upload under the caller's permissions and OAuth scopes.
class AttachmentUploadTest < Redmine::IntegrationTest
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :projects_trackers, :enumerations,
           :enabled_modules, :journals, :journal_details, :attachments, :workflows,
           :wikis, :wiki_pages, :wiki_contents

  UNKNOWN_URL = McpUploadsController::UNKNOWN_URL

  def setup
    super
    Setting.rest_api_enabled = '1'
    configure
    set_tmp_attachments_directory
    User.current = nil
  end

  def teardown
    set_fixtures_attachments_directory
    Setting.clear_cache
    User.current = nil
  end

  # --- the whole flow --------------------------------------------------------

  def test_a_file_is_uploaded_and_attached_to_an_issue
    user = User.find(2)
    upload = request_upload(user)

    assert_match %r{\Ahttps?://[^/]+/mcp/uploads/[0-9a-f]{40}\z}, upload['upload_url']
    assert_equal 'file', upload['form_field']
    assert_equal Setting.attachment_max_size.to_i.kilobytes, upload['max_bytes']
    assert_includes upload['example'], upload['upload_url']

    uploaded = nil
    assert_difference 'Attachment.count', 1 do
      uploaded = post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    end
    assert_response :created
    assert_equal 'hello.pdf', uploaded['filename']
    assert_nil Attachment.order(:id).last.container, 'the upload stays pending until a tool attaches it'

    result = nil
    assert_difference 'Issue.find(1).attachments.count', 1 do
      result = call_tool(user, 'add_issue_attachment', 'issue_id' => 1, 'upload_token' => uploaded['upload_token'],
                                                       'description' => 'Signed offer')
    end

    assert_not result['isError'], result.inspect
    attachment = Issue.find(1).attachments.order(:id).last
    payload = result['structuredContent']
    assert_equal attachment.id, payload['attachment']['id']
    assert_equal 'hello.pdf', attachment.filename
    assert_equal 'application/pdf', attachment.content_type
    assert_equal 'Signed offer', attachment.description
    assert_equal user, attachment.author
    assert_equal File.binread(redmine_fixture_file('hello.pdf')), File.binread(attachment.diskfile)

    journal = Journal.find(payload['journal_id'])
    assert_equal user, journal.user
    assert_equal [%w[attachment hello.pdf]], journal.details.map { |detail| [detail.property, detail.value] }
  end

  def test_a_file_is_uploaded_and_attached_to_a_wiki_page
    user = User.find(2)
    uploaded = upload_file(user, 'japanese-utf-8.txt', 'text/plain')
    page = Wiki.find(1).find_page('Another_page')

    result = nil
    assert_difference -> { page.attachments.count }, 1 do
      result = call_tool(user, 'add_wiki_page_attachment', 'project' => 'ecookbook', 'title' => 'Another page',
                                                           'upload_token' => uploaded['upload_token'])
    end

    assert_not result['isError'], result.inspect
    assert_equal 'japanese-utf-8.txt', result['structuredContent']['attachment']['filename']
    assert_equal user, page.attachments.order(:id).last.author
  end

  # --- the upload URL --------------------------------------------------------

  def test_an_upload_url_takes_one_request
    upload = request_upload(User.find(2))
    post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    assert_response :created

    assert_no_difference 'Attachment.count' do
      refused = post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')

      assert_response :not_found
      assert_equal UNKNOWN_URL, refused['error']
    end
  end

  def test_an_upload_url_expires
    upload = request_upload(User.find(2))

    travel(RedmineMcpPlugin::Uploads::VALIDITY + 1.minute) do
      assert_no_difference 'Attachment.count' do
        refused = post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')

        assert_response :not_found
        assert_equal UNKNOWN_URL, refused['error']
      end
    end
  end

  def test_an_unknown_url_reads_like_a_used_one
    refused = post_file("/mcp/uploads/#{'a' * 40}", 'hello.pdf', 'application/pdf')

    assert_response :not_found
    assert_equal UNKNOWN_URL, refused['error']
  end

  def test_a_url_of_a_locked_user_is_refused
    upload = request_upload(User.find(2))
    User.find(2).update_column(:status, User::STATUS_LOCKED)

    assert_no_difference 'Attachment.count' do
      post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    end
    assert_response :not_found
  end

  def test_a_url_is_refused_once_the_role_no_longer_allows_uploads
    upload = request_upload(User.find(2))
    Role.find_each { |role| role.update!(permissions: %i[view_issues]) }

    assert_no_difference 'Attachment.count' do
      post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    end
    assert_response :not_found
  end

  def test_uploading_needs_no_login_when_redmine_requires_authentication
    upload = request_upload(User.find(2))

    with_settings login_required: '1' do
      post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    end

    assert_response :created
  end

  def test_a_request_without_the_file_field_uses_the_url_up
    upload = request_upload(User.find(2))

    assert_no_difference 'Attachment.count' do
      post URI(upload['upload_url']).path, params: { other: 'value' }
    end
    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)['error'], 'multipart form field "file"'

    post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    assert_response :not_found
  end

  def test_redmines_attachment_rules_apply_to_the_upload
    with_settings attachment_extensions_denied: 'pdf' do
      upload = request_upload(User.find(2))

      assert_no_difference 'Attachment.count' do
        refused = post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')

        assert_response :unprocessable_entity
        assert_includes refused['error'], 'pdf'
      end
    end

    with_settings attachment_max_size: 0 do
      upload = request_upload(User.find(2))

      assert_no_difference 'Attachment.count' do
        post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
      end
      assert_response :unprocessable_entity
    end
  end

  def test_an_issued_url_stops_working_in_read_only_mode_and_when_the_endpoint_is_off
    upload = request_upload(User.find(2))

    [{ 'read_only' => '1' }, { 'enabled' => '0' }].each do |overrides|
      configure(overrides)

      assert_no_difference 'Attachment.count' do
        post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
      end
      assert_response :forbidden
    end

    configure
    post_file(upload['upload_url'], 'hello.pdf', 'application/pdf')
    assert_response :created, 'a refusal before the token is read does not use the URL up'
  end

  def test_only_the_newest_urls_of_a_user_stay_valid
    first = request_upload(User.find(2))
    # Core drops the least recently updated tokens; make the first one older
    # than the rest, as it would be outside a test that runs within a second.
    Token.where(user_id: 2, action: RedmineMcpPlugin::Uploads::TOKEN_ACTION).update_all(updated_on: 1.minute.ago)
    RedmineMcpPlugin::Uploads::MAX_PENDING_URLS.times { request_upload(User.find(2)) }

    post_file(first['upload_url'], 'hello.pdf', 'application/pdf')

    assert_response :not_found
    assert_equal RedmineMcpPlugin::Uploads::MAX_PENDING_URLS,
                 Token.where(user_id: 2, action: RedmineMcpPlugin::Uploads::TOKEN_ACTION).count
  end

  # --- who gets the tools ----------------------------------------------------

  def test_the_upload_tools_are_hidden_in_read_only_mode
    configure('read_only' => '1')

    names = tool_names(User.find(2))

    assert_not_includes names, 'request_attachment_upload'
    assert_not_includes names, 'add_issue_attachment'
    assert_not_includes names, 'add_wiki_page_attachment'
  end

  def test_a_wiki_only_role_gets_the_upload_and_the_wiki_tool
    Role.find_each { |role| role.update!(permissions: %i[view_wiki_pages edit_wiki_pages]) }

    names = tool_names(User.find(2))

    assert_includes names, 'request_attachment_upload'
    assert_includes names, 'add_wiki_page_attachment'
    assert_not_includes names, 'add_issue_attachment'
  end

  def test_a_role_that_can_attach_nothing_gets_none_of_the_tools
    Role.find_each { |role| role.update!(permissions: %i[view_issues view_wiki_pages add_issues]) }

    names = tool_names(User.find(2))

    assert_not_includes names, 'request_attachment_upload'
    assert_not_includes names, 'add_issue_attachment'
    assert_not_includes names, 'add_wiki_page_attachment'
  end

  # --- attaching -------------------------------------------------------------

  def test_someone_elses_upload_cannot_be_attached
    uploaded = upload_file(User.find(2), 'hello.pdf', 'application/pdf')

    assert_no_difference 'Issue.find(1).attachments.count' do
      result = call_tool(User.find(3), 'add_issue_attachment', 'issue_id' => 1,
                                                               'upload_token' => uploaded['upload_token'])

      assert_includes refusal(result), 'No pending upload of yours'
    end
  end

  def test_an_upload_is_attached_once
    user = User.find(2)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')
    call_tool(user, 'add_issue_attachment', 'issue_id' => 1, 'upload_token' => uploaded['upload_token'])

    assert_no_difference 'Attachment.where(container_type: "Issue").count' do
      result = call_tool(user, 'add_issue_attachment', 'issue_id' => 2, 'upload_token' => uploaded['upload_token'])

      assert_includes refusal(result), 'No pending upload of yours'
    end
  end

  def test_an_unknown_upload_token_is_refused
    result = call_tool(User.find(2), 'add_issue_attachment', 'issue_id' => 1, 'upload_token' => '999999.abcdef')

    assert_includes refusal(result), 'No pending upload of yours'
  end

  def test_an_invisible_issue_reads_as_absent
    # Issue 4 belongs to a private project user 3 is not a member of.
    uploaded = upload_file(User.find(3), 'hello.pdf', 'application/pdf')

    result = call_tool(User.find(3), 'add_issue_attachment', 'issue_id' => 4,
                                                             'upload_token' => uploaded['upload_token'])

    assert_equal 'No visible issue with id 4', refusal(result)
    assert_nil Attachment.find_by_token(uploaded['upload_token']).container
  end

  def test_attaching_needs_the_permission_on_the_issues_project
    # User 2 keeps Manager rights in project 1 and is a Developer in project 2.
    Role.find(2).update!(permissions: %i[view_issues])
    uploaded = upload_file(User.find(2), 'hello.pdf', 'application/pdf')

    assert_no_difference 'Issue.find(4).attachments.count' do
      result = call_tool(User.find(2), 'add_issue_attachment', 'issue_id' => 4,
                                                               'upload_token' => uploaded['upload_token'])

      assert_equal 'You do not have permission to do that', refusal(result)
    end
  end

  def test_edit_own_issues_attaches_to_the_users_own_issue_only
    Role.find(2).update!(permissions: %i[view_issues edit_own_issues])
    user = User.find(3)
    own = Issue.where(project_id: 1, author_id: user.id).first
    other = Issue.where(project_id: 1).where.not(author_id: user.id).first

    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')
    result = call_tool(user, 'add_issue_attachment', 'issue_id' => other.id,
                                                     'upload_token' => uploaded['upload_token'])
    assert_equal 'You do not have permission to do that', refusal(result)

    result = call_tool(user, 'add_issue_attachment', 'issue_id' => own.id,
                                                     'upload_token' => uploaded['upload_token'])
    assert_not result['isError'], result.inspect
    assert_equal own, Attachment.find(result['structuredContent']['attachment']['id']).container
  end

  def test_a_description_over_255_characters_is_refused_and_the_upload_stays_pending
    user = User.find(2)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')

    result = call_tool(user, 'add_issue_attachment', 'issue_id' => 1, 'upload_token' => uploaded['upload_token'],
                                                     'description' => 'x' * 256)

    assert_includes refusal(result), 'Could not add attachment'
    assert_nil Attachment.find_by_token(uploaded['upload_token']).container
  end

  def test_a_protected_wiki_page_needs_protect_wiki_pages
    Role.find(2).remove_permission!(:protect_wiki_pages)
    user = User.find(3)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')

    result = call_tool(user, 'add_wiki_page_attachment', 'project' => 'ecookbook',
                                                         'title' => 'CookBook documentation',
                                                         'upload_token' => uploaded['upload_token'])

    assert_equal 'You do not have permission to do that', refusal(result)
  end

  def test_a_missing_wiki_page_is_not_created
    user = User.find(2)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')

    assert_no_difference 'WikiPage.count' do
      result = call_tool(user, 'add_wiki_page_attachment', 'project' => 'ecookbook', 'title' => 'No such page',
                                                           'upload_token' => uploaded['upload_token'])

      assert_includes refusal(result), 'No wiki page titled'
    end
  end

  # --- OAuth scopes ----------------------------------------------------------

  def test_an_oauth_token_attaches_within_its_scopes
    user = User.find(2)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')
    headers = oauth_headers(user, scopes: 'view_issues view_project add_issue_notes')

    result = call_tool(user, 'add_issue_attachment',
                       { 'issue_id' => 1, 'upload_token' => uploaded['upload_token'] }, headers)

    assert_not result['isError'], result.inspect
  end

  def test_an_oauth_token_without_a_write_scope_cannot_attach
    user = User.find(2)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')
    headers = oauth_headers(user, scopes: 'view_issues view_project')

    assert_no_difference 'Issue.find(1).attachments.count' do
      post_mcp 'tools/call', { 'name' => 'add_issue_attachment',
                               'arguments' => { 'issue_id' => 1, 'upload_token' => uploaded['upload_token'] } },
               headers
    end

    assert_response :forbidden
    assert_includes response.headers['WWW-Authenticate'], 'add_issue_notes'
  end

  def test_an_oauth_token_with_a_wiki_scope_only_cannot_attach_to_an_issue
    user = User.find(2)
    uploaded = upload_file(user, 'hello.pdf', 'application/pdf')
    headers = oauth_headers(user, scopes: 'view_issues view_project view_wiki_pages edit_wiki_pages')

    assert_no_difference 'Issue.find(1).attachments.count' do
      post_mcp 'tools/call', { 'name' => 'add_issue_attachment',
                               'arguments' => { 'issue_id' => 1, 'upload_token' => uploaded['upload_token'] } },
               headers
    end
    assert_response :forbidden

    result = call_tool(user, 'add_wiki_page_attachment',
                       { 'project' => 'ecookbook', 'title' => 'Another page',
                         'upload_token' => uploaded['upload_token'] }, headers)
    assert_not result['isError'], result.inspect
  end

  private

  def configure(overrides = {})
    Setting.plugin_redmine_mcp_plugin =
      RedmineMcpPlugin::Settings::DEFAULTS.merge('enabled' => '1', 'read_only' => '0').merge(overrides)
    Setting.clear_cache
  end

  def request_upload(user)
    result = call_tool(user, 'request_attachment_upload')
    assert_not result['isError'], result.inspect
    result['structuredContent']
  end

  def upload_file(user, name, mime)
    uploaded = post_file(request_upload(user)['upload_url'], name, mime)
    assert_response :created
    uploaded
  end

  # Posts without any credential: the URL is all an upload carries.
  def post_file(url, name, mime)
    post URI(url).path, params: { file: uploaded_test_file(name, mime) }
    JSON.parse(response.body)
  end

  def redmine_fixture_file(name)
    Rails.root.join('test/fixtures/files', name)
  end

  def call_tool(user, name, arguments = {}, headers = api_key_headers(user))
    post_mcp 'tools/call', { 'name' => name, 'arguments' => arguments }, headers
    assert_response :success
    JSON.parse(response.body)['result']
  end

  def tool_names(user)
    post_mcp 'tools/list', nil, api_key_headers(user)
    assert_response :success
    JSON.parse(response.body)['result']['tools'].pluck('name')
  end

  def post_mcp(method, params, headers)
    body = { jsonrpc: '2.0', id: 1, method: method }
    body[:params] = params if params
    post '/mcp', params: body.to_json, headers: headers.merge('Content-Type' => 'application/json')
  end

  def refusal(result)
    assert result['isError'], "expected a refusal, got #{result.inspect}"
    result['content'].first['text']
  end

  def api_key_headers(user)
    { 'X-Redmine-API-Key' => user.api_key }
  end

  def oauth_headers(user, scopes:)
    application = Doorkeeper::Application.create!(
      name: 'MCP upload test', redirect_uri: 'https://client.example/callback', scopes: scopes
    )
    token = Doorkeeper::AccessToken.create!(
      application_id: application.id, resource_owner_id: user.id, scopes: scopes, expires_in: 7200
    )
    { 'Authorization' => "Bearer #{token.plaintext_token}" }
  end
end
