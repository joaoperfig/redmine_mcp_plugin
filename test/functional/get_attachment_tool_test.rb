# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)
require 'tmpdir'

# Covers get_attachment at the HTTP boundary: images come back as image blocks
# typed by their bytes, text as text blocks paged by characters, everything else
# is refused with the download URL, and every unavailable attachment reads the
# same. Attachments on wiki pages are served like those on issues, each under
# its container's own permission, OAuth scopes included, and get_wiki_page
# lists a page's attachments.
class GetAttachmentToolTest < Redmine::ControllerTest
  tests McpController
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :enumerations, :enabled_modules,
           :attachments, :wikis, :wiki_pages, :wiki_contents

  # Fixture attachments with a real file on disk: 16 is a PNG on private issue
  # 14, 14 a UTF-8 diff on issue 3, 4 source.rb on issue 2, 5 a Latin-1 diff,
  # 6 a zip, and 23 a PDF on a wiki page of ecookbook.
  def setup
    Setting.rest_api_enabled = '1'
    Setting.plugin_redmine_mcp_plugin = RedmineMcpPlugin::Settings::DEFAULTS.merge('enabled' => '1')
    Setting.clear_cache
    set_fixtures_attachments_directory
    User.current = nil
  end

  def teardown
    set_fixtures_attachments_directory
    Setting.clear_cache
    User.current = nil
  end

  def test_a_png_is_returned_as_an_image_block
    result = get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))

    assert_not result['isError']
    image = block(result, 'image')
    assert_equal 'image/png', image['mimeType']
    assert_equal File.binread(Attachment.find(16).diskfile), Base64.strict_decode64(image['data'])
    payload = result['structuredContent']
    assert_equal 16, payload['id']
    assert_equal 'image', payload['returned_as']
    assert_equal({ 'type' => 'Issue', 'id' => 14 }, payload['container'])
    assert_not payload.key?('data'), 'the bytes travel only in the image block'
  end

  def test_the_image_type_comes_from_the_bytes_not_the_stored_type
    Attachment.find(16).update_columns(content_type: 'image/jpeg')

    result = get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))

    assert_equal 'image/png', block(result, 'image')['mimeType']
  end

  def test_jpeg_gif_and_webp_are_recognized_by_their_signature
    { "\xFF\xD8\xFF\xE0".b => 'image/jpeg', 'GIF89a'.b => 'image/gif',
      "RIFF\x00\x00\x00\x00WEBPVP8 ".b => 'image/webp' }.each do |signature, mime|
      with_attachment_file(4, signature + ('x' * 32), filename: 'picture.bin', content_type: nil) do
        result = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

        assert_equal mime, block(result, 'image')['mimeType']
      end
    end
  end

  def test_an_image_on_a_wiki_page_is_returned
    point_wiki_attachment_at_the_png

    result = get_attachment({ 'attachment_id' => 23 }, api_key_headers(User.find(2)))

    assert_not result['isError'], result['content'].first['text']
    assert_equal 'image/png', block(result, 'image')['mimeType']
    assert_equal 'WikiPage', result['structuredContent']['container']['type']
    assert_equal 'ecookbook', result['structuredContent']['project']
  end

  def test_text_is_returned_as_a_text_block
    result = get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))

    assert_not result['isError']
    text = File.binread(Attachment.find(14).diskfile).force_encoding('UTF-8')
    assert_equal text, block(result, 'text')['text']
    payload = result['structuredContent']
    assert_equal 'text', payload['returned_as']
    assert_equal text.length, payload['total_chars']
    assert_not payload['has_more']
  end

  def test_source_code_is_text_by_its_file_name
    # Stored as application/x-ruby, which is not a text type; the .rb name is.
    result = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

    assert_not result['isError']
    assert_includes block(result, 'text')['text'], 'frozen_string_literal'
  end

  def test_long_text_is_paged_by_characters
    page = RedmineMcpPlugin::Tools::GetAttachment::TEXT_PAGE_CHARS
    content = "#{'a' * (page - 2)}éétail"

    with_attachment_file(4, content, filename: 'big.log', content_type: 'text/plain') do
      first = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))
      assert_equal "#{'a' * (page - 2)}éé", block(first, 'text')['text']
      assert first['structuredContent']['has_more']
      assert_equal page + 4, first['structuredContent']['total_chars']

      rest = get_attachment({ 'attachment_id' => 4, 'offset' => page }, api_key_headers(User.find(2)))
      assert_equal 'tail', block(rest, 'text')['text']
      assert_not rest['structuredContent']['has_more']
    end
  end

  def test_other_types_are_refused_with_the_download_url
    [[6, 'application/zip'], [23, 'application/pdf']].each do |id, type|
      result = get_attachment({ 'attachment_id' => id }, api_key_headers(User.find(2)))

      assert result['isError']
      assert_includes result['content'].first['text'], type
      assert_includes result['content'].first['text'], "/attachments/download/#{id}/"
    end
  end

  def test_text_that_is_not_utf8_is_refused
    result = get_attachment({ 'attachment_id' => 5 }, api_key_headers(User.find(2)))

    assert result['isError']
    assert_includes result['content'].first['text'], 'text/x-diff'
  end

  def test_svg_and_html_are_never_returned
    Attachment.find(14).update_columns(content_type: 'text/html')
    assert get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))['isError']

    Attachment.find(14).update_columns(content_type: 'text/plain', filename: 'notes.html')
    assert get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))['isError']

    Attachment.find(16).update_columns(content_type: 'image/svg+xml')
    assert get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))['isError']
  end

  def test_files_over_the_limits_are_refused
    max_read = RedmineMcpPlugin::Resources::MAX_READ_BYTES
    Attachment.find(14).update_columns(filesize: max_read + 1)
    result = get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))
    assert result['isError']
    assert_includes result['content'].first['text'], "#{max_read}-byte limit"

    max_image = RedmineMcpPlugin::Tools::GetAttachment::MAX_IMAGE_BYTES
    Attachment.find(16).update_columns(filesize: max_image + 1)
    result = get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))
    assert result['isError']
    assert_includes result['content'].first['text'], "#{max_image}-byte limit"
    assert_includes result['content'].first['text'], '/attachments/download/16/'
  end

  def test_missing_invisible_and_unattached_attachments_read_the_same
    # Attachment 7 is on issue 4 in the private onlinestore project, which user
    # 7 is not a member of.
    missing = get_attachment({ 'attachment_id' => 999_999 }, api_key_headers(User.find(7)))
    invisible = get_attachment({ 'attachment_id' => 7 }, api_key_headers(User.find(7)))
    Attachment.find(4).update_columns(container_id: nil, container_type: nil)
    unattached = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

    [missing, invisible, unattached].each { |result| assert result['isError'] }
    messages = [missing, invisible, unattached].map { |result| result['content'].first['text'].sub(/\d+/, 'N') }
    assert_equal 1, messages.uniq.size, messages.inspect
  end

  def test_it_is_listed_as_a_read_tool_in_read_only_mode
    post_mcp rpc('tools/list'), api_key_headers(User.find(2))

    tool = json_body['result']['tools'].find { |entry| entry['name'] == 'get_attachment' }
    assert tool, 'get_attachment is listed'
    assert tool['annotations']['readOnlyHint']
  end

  def test_oauth_without_view_issues_or_view_wiki_pages_is_challenged
    post_mcp rpc('tools/call', { 'name' => 'get_attachment', 'arguments' => { 'attachment_id' => 14 } }),
             oauth_headers(User.find(2), scopes: 'view_project')

    assert_response :forbidden
    assert_includes response.headers['WWW-Authenticate'], 'scope="view_issues view_project"'
  end

  def test_oauth_scopes_apply_per_container
    # A wiki-only token passes the gate through the view_wiki_pages alternative
    # but still cannot read an issue's attachment.
    point_wiki_attachment_at_the_png
    headers = oauth_headers(User.find(2), scopes: 'view_wiki_pages')

    issue_result = get_attachment({ 'attachment_id' => 14 }, headers)
    assert issue_result['isError']
    assert_includes issue_result['content'].first['text'], 'No visible attachment'

    wiki_result = get_attachment({ 'attachment_id' => 23 }, headers)
    assert_not wiki_result['isError'], wiki_result['content'].first['text']
    assert_equal 'image/png', block(wiki_result, 'image')['mimeType']
  end

  # Wiki page 1 of ecookbook holds attachments 23 and 24.
  def test_get_wiki_page_lists_its_attachments_on_request
    wiki_page = { 'project' => 'ecookbook', 'title' => 'CookBook_documentation' }

    plain = call_tool('get_wiki_page', wiki_page, api_key_headers(User.find(2)))['structuredContent']
    assert_equal 2, plain['attachments_count']
    assert_not plain.key?('attachments')

    listed = call_tool('get_wiki_page', wiki_page.merge('include_attachments' => true),
                       api_key_headers(User.find(2)))['structuredContent']['attachments']
    assert_equal [23, 24], listed['items'].pluck('id').sort
    item = listed['items'].find { |entry| entry['id'] == 23 }
    assert_equal 'ecookbook-gantt.pdf', item['filename']
    assert_includes item['human_download_url'], '/attachments/download/23/'
    assert_not item.key?('resource_uri'), 'only issue attachments have a resource URI'
  end

  def test_get_wiki_page_attachments_are_paginated
    arguments = { 'project' => 'ecookbook', 'title' => 'CookBook_documentation',
                  'include_attachments' => true, 'attachments_limit' => 1 }

    page = call_tool('get_wiki_page', arguments, api_key_headers(User.find(2)))['structuredContent']['attachments']

    assert_equal 2, page['total_count']
    assert_equal 1, page['items'].size
    assert page['has_more']
  end

  private

  def get_attachment(arguments, headers)
    call_tool('get_attachment', arguments, headers)
  end

  def call_tool(name, arguments, headers)
    post_mcp rpc('tools/call', { 'name' => name, 'arguments' => arguments }), headers
    assert_response :success
    json_body['result']
  end

  # The content block of +type+ after the JSON metadata block.
  def block(result, type)
    blocks = result['content'].drop(1).select { |entry| entry['type'] == type }
    assert blocks.present?, "expected a #{type} block in #{result['content'].map { |entry| entry['type'] }}"
    blocks.first
  end

  # Attachment 23 is a PDF on a wiki page; point it at the fixture PNG.
  def point_wiki_attachment_at_the_png
    Attachment.find(23).update_columns(disk_directory: '2010/11', disk_filename: '101123161450_testfile_1.png',
                                       filename: 'diagram.png', content_type: 'image/png', filesize: 2654)
  end

  # Serves +content+ as attachment +id+ from a temporary storage directory.
  def with_attachment_file(id, content, filename:, content_type:)
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, 'file.bin'), content)
      Attachment.storage_path = dir
      Attachment.find(id).update_columns(disk_directory: nil, disk_filename: 'file.bin', filename: filename,
                                         content_type: content_type, filesize: content.bytesize)
      yield
    ensure
      set_fixtures_attachments_directory
    end
  end

  def rpc(method, params = nil, id: 1)
    body = { jsonrpc: '2.0', id: id, method: method }
    body[:params] = params if params
    body.to_json
  end

  def post_mcp(payload, headers = {})
    @request.headers.merge!('Authorization' => nil, 'X-Redmine-API-Key' => nil, 'Origin' => nil)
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
      name: 'MCP attachment test', redirect_uri: 'https://client.example/callback', scopes: scopes
    )
    token = Doorkeeper::AccessToken.create!(
      application_id: application.id, resource_owner_id: user.id, scopes: scopes, expires_in: 7200
    )
    { 'Authorization' => "Bearer #{token.plaintext_token}" }
  end
end
