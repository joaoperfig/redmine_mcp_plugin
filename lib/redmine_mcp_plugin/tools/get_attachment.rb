# frozen_string_literal: true

require 'base64'

module RedmineMcpPlugin
  module Tools
    # Returns an attachment's content to the model itself: images as an MCP
    # image block, which clients hand to the model as a picture, and UTF-8 text
    # as a text block. The attachment resource stays for clients that let the
    # user pick files, but most clients never let the model read a resource on
    # its own, so a screenshot on an issue was out of the model's reach.
    #
    # Any container Redmine attaches files to is served, not only issues.
    # Attachment#visible? applies the container's own view permission
    # (view_issues, view_wiki_pages, view_documents, view_files...) through
    # User#allowed_to?, so the token's OAuth scopes narrow it too. The declared
    # permission and its alternative only keep the tool away from callers who
    # can view neither issues nor wiki pages.
    class GetAttachment < Base
      tool_name 'get_attachment'
      title 'Get attachment'
      description 'Fetch the content of one attachment by id. PNG, JPEG, GIF and WebP images are ' \
                  'returned as images you can see, and text files as text, up to 100000 characters ' \
                  'per call (pass offset for the rest). Other types, such as PDF or Office files, are ' \
                  'refused with a download link. Get attachment ids from get_issue with ' \
                  'include_attachments.'
      permission :view_issues
      permission_alternatives view_issues: %i[view_wiki_pages]
      input_schema(
        'type' => 'object',
        'properties' => {
          'attachment_id' => { 'type' => 'integer', 'description' => 'Attachment id.' },
          'offset' => { 'type' => 'integer', 'minimum' => 0,
                        'description' => 'For a text attachment, the character to start from. Defaults to 0.' }
        },
        'required' => %w[attachment_id],
        'additionalProperties' => false
      )

      # Raw bytes an image may have, so the base64 an image block carries stays
      # within the 5 MiB that model APIs such as Anthropic's accept per image.
      MAX_IMAGE_BYTES = Resources::MAX_READ_BYTES * 3 / 4

      # Characters of text per call, roughly 25,000 tokens, so one long log
      # cannot fill the model's context. The rest is read with offset.
      TEXT_PAGE_CHARS = 100_000

      # Extensions refused even when neither the stored content type nor
      # Redmine's MIME table names an active format, because Redmine treats any
      # file its syntax highlighter recognizes as text.
      ACTIVE_EXTENSIONS = %w[.htm .html .xhtml .svg .svgz].freeze

      PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b.freeze
      JPEG_SIGNATURE = "\xFF\xD8\xFF".b.freeze

      private

      def perform(arguments)
        attachment = find_attachment(arguments['attachment_id'])
        unsupported!(attachment) if active?(attachment)
        check_size!(attachment, Resources::MAX_READ_BYTES, File.size(attachment.diskfile))

        bytes = File.binread(attachment.diskfile)
        mime = image_type(bytes)
        return image(attachment, bytes, mime) if mime

        text = text_of(attachment, bytes)
        unsupported!(attachment) if text.nil?

        text_page(attachment, text, offset_for(arguments))
      end

      def content_blocks(_payload)
        [@content_block].compact
      end

      # One message for an absent, invisible, unattached or unreadable
      # attachment, so the tool cannot be used to probe which ids exist. An
      # attachment without a container is a pending upload that Redmine shows
      # only to its author, outside any project permission, so it is refused.
      def find_attachment(id)
        attachment = Attachment.find_by(id: id.to_i)
        found = attachment&.container && attachment.visible?(user) && attachment.readable?
        raise ToolError, "No visible attachment with id #{id.inspect}" unless found

        attachment
      end

      def image(attachment, bytes, mime)
        check_size!(attachment, MAX_IMAGE_BYTES, bytes.bytesize)
        @content_block = { type: 'image', data: Base64.strict_encode64(bytes), mimeType: mime }
        metadata(attachment).merge(returned_as: 'image', image_type: mime)
      end

      def text_page(attachment, text, offset)
        page = text[offset, TEXT_PAGE_CHARS] || ''
        @content_block = { type: 'text', text: page } unless page.empty?
        metadata(attachment).merge(
          returned_as: 'text',
          total_chars: text.length,
          offset: offset,
          returned_chars: page.length,
          has_more: offset + page.length < text.length
        )
      end

      # The bytes decide whether a file is an image, not the stored content
      # type: a client forwards the type with the data, and a model API refuses
      # an image whose bytes do not match it.
      def image_type(bytes)
        if bytes.start_with?(PNG_SIGNATURE)
          'image/png'
        elsif bytes.start_with?(JPEG_SIGNATURE)
          'image/jpeg'
        elsif bytes.start_with?('GIF87a', 'GIF89a')
          'image/gif'
        elsif bytes.start_with?('RIFF') && bytes.byteslice(8, 4) == 'WEBP'
          'image/webp'
        end
      end

      # Text when the stored type or the file name says so, and the bytes are
      # UTF-8 with no NUL byte. A byte order mark is dropped.
      def text_of(attachment, bytes)
        return unless Resources.textual?(attachment.content_type) ||
                      Resources.textual?(Redmine::MimeType.of(attachment.filename)) ||
                      attachment.is_text?

        text = bytes.dup.force_encoding(Encoding::UTF_8)
        return unless text.valid_encoding? && !text.include?("\0")

        text.delete_prefix("﻿")
      end

      # SVG and (X)HTML can carry script, so they are never returned, by the
      # stored type, by the type of the file name, or by extension.
      def active?(attachment)
        types = [attachment.content_type, Redmine::MimeType.of(attachment.filename)]
        types.any? { |type| Resources.active_type?(type) } ||
          ACTIVE_EXTENSIONS.include?(File.extname(attachment.filename.to_s).downcase)
      end

      # Checks the stored size too, so a metadata mismatch is refused the same
      # way Resources refuses it.
      def check_size!(attachment, limit, actual)
        size = [attachment.filesize.to_i, actual.to_i].max
        return if size <= limit

        raise ToolError, "Attachment #{attachment.id} (#{attachment.filename}) is #{size} bytes, above the " \
                         "#{limit}-byte limit of this tool. Download it at #{Resources.download_url(attachment)}."
      end

      def unsupported!(attachment)
        type = attachment.content_type.presence
        kind = type ? "of type #{type}" : 'of unknown type'
        raise ToolError, "Attachment #{attachment.id} (#{attachment.filename}) is #{kind}. This tool returns " \
                         'only PNG, JPEG, GIF and WebP images and UTF-8 text. Download it at ' \
                         "#{Resources.download_url(attachment)}."
      end

      def metadata(attachment)
        {
          id: attachment.id,
          filename: attachment.filename,
          filesize: attachment.filesize,
          content_type: attachment.content_type.presence,
          description: attachment.description.presence,
          author: identity(attachment.author),
          created_on: iso(attachment.created_on),
          container: { type: attachment.container_type, id: attachment.container_id },
          project: attachment.project&.identifier,
          human_download_url: Resources.download_url(attachment)
        }
      end
    end
  end
end
