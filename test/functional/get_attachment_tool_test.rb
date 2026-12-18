# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)
require 'tmpdir'

# Covers get_attachment at the HTTP boundary: images come back as image blocks
# typed and sized from their bytes, text as text blocks paged by characters,
# everything else is refused with the download URL, and every unavailable
# attachment reads the same. Each core container is served under its own view
# permission, OAuth scopes included, and get_wiki_page lists a page's
# attachments.
class GetAttachmentToolTest < Redmine::ControllerTest
  tests McpController
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :enumerations, :enabled_modules,
           :attachments, :wikis, :wiki_pages, :wiki_contents, :documents

  # Fixture attachments with a real file on disk: 16 is a PNG on private issue
  # 14, 14 a UTF-8 diff on issue 3, 4 source.rb on issue 2, 5 a Latin-1 diff, 6
  # a zip, and 23 a PDF on a wiki page of ecookbook. 24, a WebP on the same
  # page, has no file.
  FIXTURE_PNG = { disk_directory: '2010/11', disk_filename: '101123161450_testfile_1.png',
                  content_type: 'image/png', filesize: 2654 }.freeze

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

  def test_a_png_is_returned_as_an_image_block_without_structured_content
    result = get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))

    assert_not result['isError']
    image = block(result, 'image')
    assert_equal 'image/png', image['mimeType']
    assert_equal File.binread(Attachment.find(16).diskfile), Base64.strict_decode64(image['data'])
    assert_not result.key?('structuredContent'), 'the image must not be separable from its metadata'
    metadata = meta(result)
    assert_equal 16, metadata['id']
    assert_equal 'image', metadata['returned_as']
    assert_equal({ 'type' => 'Issue', 'id' => 14 }, metadata['container'])
    assert metadata['width'].positive? && metadata['height'].positive?
  end

  def test_the_image_type_comes_from_the_bytes_not_the_stored_type
    Attachment.find(16).update_columns(content_type: 'image/jpeg')

    result = get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))

    assert_equal 'image/png', block(result, 'image')['mimeType']
  end

  def test_jpeg_gif_and_webp_sizes_are_read_from_their_headers
    images = [[jpeg(640, 480), 'image/jpeg', [640, 480]],
              [gif(320, 200), 'image/gif', [320, 200]],
              [webp(7000, 3), 'image/webp', [7000, 3]]]

    images.each do |bytes, mime, size|
      with_attachment_file(4, bytes, filename: 'picture.bin', content_type: nil) do
        result = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

        assert_equal mime, block(result, 'image')['mimeType']
        assert_equal size, [meta(result)['width'], meta(result)['height']]
      end
    end
  end

  def test_images_over_8000_pixels_on_a_side_are_refused
    wide_png = File.binread(Attachment.find(16).diskfile)
    wide_png[16, 4] = [9000].pack('N')

    [wide_png, gif(100, 8001)].each do |bytes|
      with_attachment_file(4, bytes, filename: 'picture.bin', content_type: nil) do
        text = refusal(get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2))))

        assert_includes text, '8000-pixel limit'
      end
    end
  end

  def test_a_damaged_image_header_is_refused
    with_attachment_file(4, 'GIF89a'.b, filename: 'picture.gif', content_type: 'image/gif') do
      text = refusal(get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2))))

      assert_includes text, 'damaged or unsupported image/gif image'
    end
  end

  def test_an_image_on_a_wiki_page_is_returned
    Attachment.find(23).update_columns(FIXTURE_PNG.merge(filename: 'diagram.png'))

    result = get_attachment({ 'attachment_id' => 23 }, api_key_headers(User.find(2)))

    assert_not result['isError'], result['content'].first['text']
    assert_equal 'image/png', block(result, 'image')['mimeType']
    assert_equal 'WikiPage', meta(result)['container']['type']
    assert_equal 'ecookbook', meta(result)['project']
  end

  def test_files_on_documents_and_project_files_are_returned
    # Attachment 2 is on document 1 and attachment 8 among ecookbook's files.
    { 2 => 'Document', 8 => 'Project' }.each do |id, container|
      Attachment.find(id).update_columns(FIXTURE_PNG.merge(filename: 'diagram.png'))

      result = get_attachment({ 'attachment_id' => id }, api_key_headers(User.find(1)))

      assert_not result['isError'], result['content'].first['text']
      assert_equal container, meta(result)['container']['type']
    end
  end

  def test_text_is_returned_as_a_text_block
    result = get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))

    assert_not result['isError']
    text = File.binread(Attachment.find(14).diskfile).force_encoding('UTF-8')
    assert_equal text, block(result, 'text')['text']
    metadata = meta(result)
    assert_equal 'text', metadata['returned_as']
    assert_equal text.length, metadata['total_chars']
    assert_not metadata['has_more']
  end

  def test_source_code_is_text_by_its_file_name
    # Stored as application/x-ruby, which is not a text type; the .rb name is.
    result = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

    assert_not result['isError']
    assert_includes block(result, 'text')['text'], 'frozen_string_literal'
  end

  def test_a_byte_order_mark_is_dropped
    with_attachment_file(4, "#{[0xFEFF].pack('U')}hello", filename: 'note.txt', content_type: 'text/plain') do
      result = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

      assert_equal 'hello', block(result, 'text')['text']
    end
  end

  def test_long_text_is_paged_by_characters
    page = RedmineMcpPlugin::Tools::GetAttachment::TEXT_PAGE_CHARS
    content = "#{'a' * (page - 2)}éétail"

    with_attachment_file(4, content, filename: 'big.log', content_type: 'text/plain') do
      first = get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))
      assert_equal "#{'a' * (page - 2)}éé", block(first, 'text')['text']
      assert meta(first)['has_more']
      assert_equal page + 4, meta(first)['total_chars']

      rest = get_attachment({ 'attachment_id' => 4, 'offset' => page }, api_key_headers(User.find(2)))
      assert_equal 'tail', block(rest, 'text')['text']
      assert_not meta(rest)['has_more']
    end
  end

  def test_an_offset_past_the_end_returns_an_empty_page
    result = get_attachment({ 'attachment_id' => 14, 'offset' => 10**20 }, api_key_headers(User.find(2)))

    assert_not result['isError'], result['content'].first['text']
    assert_equal 1, result['content'].size, 'an empty page has no text block'
    assert_equal 0, meta(result)['returned_chars']
    assert_not meta(result)['has_more']
  end

  def test_other_types_are_refused_with_the_download_url
    [[6, 'application/zip'], [23, 'application/pdf']].each do |id, type|
      text = refusal(get_attachment({ 'attachment_id' => id }, api_key_headers(User.find(2))))

      assert_includes text, "of type #{type}"
      assert_includes text, "/attachments/download/#{id}/"
    end
  end

  def test_text_that_is_not_utf8_is_refused
    text = refusal(get_attachment({ 'attachment_id' => 5 }, api_key_headers(User.find(2))))

    assert_includes text, 'is not plain UTF-8 text'
  end

  def test_files_typed_or_named_as_html_or_svg_are_never_returned
    Attachment.find(14).update_columns(content_type: 'text/html')
    assert_includes refusal(get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))),
                    'HTML or SVG'

    Attachment.find(14).update_columns(content_type: 'text/plain', filename: 'notes.xhtml')
    assert_includes refusal(get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))),
                    'HTML or SVG'

    Attachment.find(16).update_columns(content_type: 'image/svg+xml')
    assert_includes refusal(get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1)))),
                    'HTML or SVG'
  end

  def test_files_over_the_limits_are_refused
    max_read = RedmineMcpPlugin::Resources::MAX_READ_BYTES
    Attachment.find(14).update_columns(filesize: max_read + 1)
    text = refusal(get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2))))
    assert_includes text, "#{max_read}-byte limit"

    max_image = RedmineMcpPlugin::Tools::GetAttachment::MAX_IMAGE_BYTES
    Attachment.find(16).update_columns(filesize: max_image + 1)
    text = refusal(get_attachment({ 'attachment_id' => 16 }, api_key_headers(User.find(1))))
    assert_includes text, "#{max_image}-byte limit"
    assert_includes text, '/attachments/download/16/'
  end

  def test_every_unavailable_attachment_reads_the_same
    # Attachment 7 is on issue 4 in the private onlinestore project, which user
    # 7 is not a member of; attachment 24 has no file on disk.
    results = [
      get_attachment({ 'attachment_id' => 999_999 }, api_key_headers(User.find(7))),
      get_attachment({ 'attachment_id' => 7 }, api_key_headers(User.find(7))),
      get_attachment({ 'attachment_id' => 24 }, api_key_headers(User.find(2)))
    ]
    Attachment.find(14).update_columns(container_type: 'NoSuchPluginContainer')
    results << get_attachment({ 'attachment_id' => 14 }, api_key_headers(User.find(2)))
    Attachment.find(4).update_columns(container_id: nil, container_type: nil)
    results << get_attachment({ 'attachment_id' => 4 }, api_key_headers(User.find(2)))

    messages = results.map { |result| refusal(result).sub(/\d+/, 'N') }
    assert_equal ['No visible attachment with id N'], messages.uniq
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
    Attachment.find(23).update_columns(FIXTURE_PNG.merge(filename: 'diagram.png'))
    headers = oauth_headers(User.find(2), scopes: 'view_wiki_pages')

    assert_includes refusal(get_attachment({ 'attachment_id' => 14 }, headers)), 'No visible attachment'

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

  # The metadata in the leading JSON text block.
  def meta(result)
    JSON.parse(result['content'].first['text'])
  end

  # The content block of +type+ after the JSON metadata block.
  def block(result, type)
    blocks = result['content'].drop(1).select { |entry| entry['type'] == type }
    assert blocks.present?, "expected a #{type} block in #{result['content'].map { |entry| entry['type'] }}"
    blocks.first
  end

  def refusal(result)
    assert result['isError'], 'expected a refusal'
    result['content'].first['text']
  end

  # Minimal headers carrying a size, enough for the tool to read it.
  def jpeg(width, height)
    "\xFF\xD8\xFF\xE0\x00\x10".b + ('J' * 14) + "\xFF\xC0\x00\x11\x08".b + [height, width].pack('nn') + ("\0" * 10)
  end

  def gif(width, height)
    'GIF89a'.b + [width, height].pack('vv') + ("\0" * 16)
  end

  def webp(width, height)
    'RIFF'.b + [0].pack('V') + 'WEBPVP8X' + [10].pack('V') + ("\0" * 4) +
      [(width - 1) & 0xFFFF, (width - 1) >> 16, (height - 1) & 0xFFFF, (height - 1) >> 16].pack('vCvC')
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
