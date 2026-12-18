# frozen_string_literal: true

require 'base64'

module RedmineMcpPlugin
  module Tools
    # Returns an attachment's content to the model: images as an MCP image
    # block, which clients pass to the model as a picture, and UTF-8 text as a
    # text block. The attachment Resource is selected by the client or user;
    # this tool is called by the model itself.
    #
    # Attachment#visible? applies the container's own view permission
    # (view_issues, view_wiki_pages, view_documents, view_files...) through
    # User#allowed_to?, so OAuth scopes narrow it too. The declared permission
    # and its alternative only keep the tool away from callers who can view
    # neither issues nor wiki pages.
    class GetAttachment < Base
      # Raw bytes an image may have, so the base64 an image block carries stays
      # within the 5 MiB that model APIs such as Anthropic's accept per image.
      MAX_IMAGE_BYTES = 5 * 1024 * 1024 * 3 / 4

      # Model APIs such as Anthropic's refuse an image wider or taller than
      # this, and a client that keeps the refused result in its history cannot
      # go on with the conversation.
      MAX_IMAGE_SIDE = 8000

      # Characters of text per call, about 25,000 tokens of English, so one long
      # log cannot fill the model's context. The rest is read with offset.
      TEXT_PAGE_CHARS = 100_000

      # Containers whose attachment visibility Redmine core defines. Another
      # plugin's container is refused: its attachments_visible? may ignore OAuth
      # scopes, and the type of an uninstalled plugin no longer loads.
      CONTAINER_TYPES = %w[Issue WikiPage Document Project Version News Message].freeze

      PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b.freeze
      JPEG_SIGNATURE = "\xFF\xD8\xFF".b.freeze
      VP8_START_CODE = "\x9D\x01\x2A".b.freeze

      # JPEG start-of-frame markers, which carry the image size. C4, C8 and CC
      # fall in the same range but mark other segments.
      JPEG_FRAME_MARKERS = ((0xC0..0xCF).to_a - [0xC4, 0xC8, 0xCC]).freeze

      tool_name 'get_attachment'
      title 'Get attachment'
      description 'Fetch the content of one attachment by id. PNG, JPEG, GIF and WebP images are ' \
                  "returned as images you can see, and text files as text, up to #{TEXT_PAGE_CHARS} " \
                  'characters per call (pass offset for the rest). Other types, such as PDF or Office ' \
                  'files, are refused with a download link. Get attachment ids from get_issue or ' \
                  'get_wiki_page with include_attachments.'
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

      private

      def perform(arguments)
        attachment = find_attachment(arguments['attachment_id'])
        refuse!(attachment, 'is HTML or SVG, which this tool never returns') if active?(attachment)
        check_size!(attachment, Resources::MAX_READ_BYTES, File.size(attachment.diskfile))

        mime = image_type(File.binread(attachment.diskfile, 12).to_s)
        return image(attachment, mime) if mime

        refuse!(attachment, unsupported_type(attachment)) unless textual?(attachment)
        text_page(attachment, utf8_text(attachment), offset_for(arguments))
      end

      # The metadata goes in the JSON text block and the image or text in a
      # block of its own, without structured content: a client that hands the
      # model structuredContent instead of the content blocks would pass on the
      # metadata without what it describes.
      def success(payload)
        MCP::Tool::Response.new([{ type: 'text', text: JSON.pretty_generate(payload) }, *[@content_block].compact])
      end

      # One message for an absent, invisible or unreadable attachment, and for
      # one outside the core containers, including a pending upload, which has
      # no container. The tool cannot be used to probe which ids exist.
      def find_attachment(id)
        attachment = Attachment.find_by(id: id.to_i)
        found = CONTAINER_TYPES.include?(attachment&.container_type) && attachment.container &&
                attachment.visible?(user) && attachment.readable?
        raise ToolError, "No visible attachment with id #{id.inspect}" unless found

        attachment
      end

      def image(attachment, mime)
        bytes = File.binread(attachment.diskfile)
        check_size!(attachment, MAX_IMAGE_BYTES, bytes.bytesize)

        width, height = image_size(bytes, mime)
        refuse!(attachment, "is a damaged or unsupported #{mime} image") unless width&.positive? && height&.positive?
        if [width, height].max > MAX_IMAGE_SIDE
          refuse!(attachment, "is #{width}x#{height} pixels, above the #{MAX_IMAGE_SIDE}-pixel limit per side")
        end

        @content_block = { type: 'image', data: Base64.strict_encode64(bytes), mimeType: mime }
        metadata(attachment).merge(returned_as: 'image', image_type: mime, width: width, height: height)
      end

      # An offset past the end returns an empty page; it is clamped before
      # slicing so a huge offset cannot overflow String#[].
      def text_page(attachment, text, offset)
        total = text.length
        page = text[[offset, total].min, TEXT_PAGE_CHARS]
        @content_block = { type: 'text', text: page } unless page.empty?
        metadata(attachment).merge(
          returned_as: 'text',
          total_chars: total,
          offset: offset,
          returned_chars: page.length,
          has_more: offset + page.length < total
        )
      end

      # The bytes decide whether a file is an image, not the stored content
      # type: a client forwards the type with the data, and a model API refuses
      # an image whose bytes do not match it.
      def image_type(header)
        if header.start_with?(PNG_SIGNATURE)
          'image/png'
        elsif header.start_with?(JPEG_SIGNATURE)
          'image/jpeg'
        elsif header.start_with?('GIF87a', 'GIF89a')
          'image/gif'
        elsif header.start_with?('RIFF') && header.byteslice(8, 4) == 'WEBP'
          'image/webp'
        end
      end

      # Width and height from the image header, or nil when the header is
      # truncated or malformed.
      def image_size(bytes, mime)
        case mime
        when 'image/png'
          bytes.byteslice(16, 8).unpack('NN') if bytes.bytesize >= 24 && bytes.byteslice(12, 4) == 'IHDR'
        when 'image/gif'
          bytes.byteslice(6, 4).unpack('vv') if bytes.bytesize >= 10
        when 'image/webp'
          webp_size(bytes)
        when 'image/jpeg'
          jpeg_size(bytes)
        end
      end

      def webp_size(bytes)
        return if bytes.bytesize < 30

        case bytes.byteslice(12, 4)
        when 'VP8 '
          bytes.byteslice(26, 4).unpack('vv').map { |side| side & 0x3FFF } if bytes.byteslice(23, 3) == VP8_START_CODE
        when 'VP8L'
          bits = bytes.byteslice(21, 4).unpack1('V')
          [(bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1] if bytes.getbyte(20) == 0x2F
        when 'VP8X'
          width_low, width_high, height_low, height_high = bytes.byteslice(24, 6).unpack('vCvC')
          [width_low + (width_high << 16) + 1, height_low + (height_high << 16) + 1]
        end
      end

      # The size is in the first start-of-frame segment, after any metadata
      # segments such as EXIF.
      def jpeg_size(bytes)
        position = 2
        while position + 9 <= bytes.bytesize
          return unless bytes.getbyte(position) == 0xFF

          marker = bytes.getbyte(position + 1)
          if marker == 0xFF
            position += 1
          elsif JPEG_FRAME_MARKERS.include?(marker)
            return bytes.byteslice(position + 5, 4).unpack('nn').reverse
          else
            position += 2 + bytes.byteslice(position + 2, 2).unpack1('n')
          end
        end
      end

      # Redmine treats any file its syntax highlighter recognizes as text, so
      # source code counts even when stored with a generic type. As in Redmine's
      # own attachment view, media and PDFs are not text, though newer
      # highlighters have lexers for some of them.
      def textual?(attachment)
        return true if Resources.textual?(attachment.content_type) ||
                       Resources.textual?(Redmine::MimeType.of(attachment.filename))

        attachment.is_text? &&
          !(attachment.is_image? || attachment.is_pdf? || attachment.is_video? || attachment.is_audio?)
      end

      def utf8_text(attachment)
        text = File.binread(attachment.diskfile).force_encoding(Encoding::UTF_8)
        refuse!(attachment, 'is not plain UTF-8 text') unless text.valid_encoding? && !text.include?("\0")

        text.delete_prefix("\uFEFF")
      end

      # SVG and HTML can carry script. The type of the file name also catches
      # one stored with a generic type, which would otherwise pass as text.
      def active?(attachment)
        [attachment.content_type, Redmine::MimeType.of(attachment.filename)].any? do |type|
          Resources.active_type?(type)
        end
      end

      # The stored size counts too, so a metadata mismatch is refused the way
      # Resources refuses it.
      def check_size!(attachment, limit, actual)
        size = [attachment.filesize.to_i, actual.to_i].max
        refuse!(attachment, "is #{size} bytes, above the #{limit}-byte limit of this tool") if size > limit
      end

      def unsupported_type(attachment)
        type = attachment.content_type.presence
        "is #{type ? "of type #{type}" : 'of unknown type'}; this tool returns only PNG, JPEG, GIF and " \
          'WebP images and UTF-8 text'
      end

      def refuse!(attachment, reason)
        raise ToolError, "Attachment #{attachment.id} (#{attachment.filename}) #{reason}. " \
                         "Download it at #{Resources.download_url(attachment)}."
      end

      def metadata(attachment)
        attachment_metadata(attachment).merge(
          container: { type: attachment.container_type, id: attachment.container_id },
          project: attachment.project&.identifier
        )
      end
    end
  end
end
