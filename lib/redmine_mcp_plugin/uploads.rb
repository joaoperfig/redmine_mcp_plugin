# frozen_string_literal: true

module RedmineMcpPlugin
  # Lets a client hand Redmine a local file without the model writing out its
  # bytes. A tool issues a single-use upload URL, the client posts the file to
  # it over plain HTTP, and the pending attachment that results is attached to
  # an issue or wiki page by a second tool call.
  #
  # The URL is a capability: it carries no MCP credential, so everything it
  # allows is deliberately small. It creates one pending attachment owned by
  # the user who asked for it, which is what Redmine's own upload endpoint
  # gives that user, and it attaches nothing. Attaching goes back through the
  # MCP endpoint, where role permissions, record visibility and OAuth scopes
  # apply as for every other write tool.
  module Uploads
    TOKEN_ACTION = 'mcp_upload'

    # Long enough to run one upload command, short enough that a URL left in a
    # transcript is useless soon after.
    VALIDITY = 15.minutes

    # Unused URLs one user may hold; asking for another drops the oldest.
    MAX_PENDING_URLS = 20

    FORM_FIELD = 'file'

    Url = Struct.new(:url, :expires_at)

    class << self
      # Issues a single-use upload URL for +user+. Built from the
      # administrator's configured host, like Resources.download_url, because a
      # tool runs without an HTTP request context.
      def issue(user)
        register_token_action
        token = Token.create!(user: user, action: TOKEN_ACTION)
        Url.new("#{Setting.protocol}://#{Setting.host_name}/mcp/uploads/#{token.value}",
                token.created_on + VALIDITY)
      end

      # Consumes the URL token +value+ and returns its user, or nil when the
      # token is unknown, expired, already used, or its user may no longer
      # upload. The token is deleted before anything else is decided, so each
      # URL admits one request whatever that request's outcome, and of two
      # concurrent requests only the one whose delete removed the row proceeds.
      def claim(value)
        token = Token.find_token(TOKEN_ACTION, value)
        return if token.nil?
        return unless Token.where(id: token.id).delete_all == 1
        return if token.created_on < VALIDITY.ago

        user = token.user
        user if user.active? && may_upload?(user)
      end

      # The pending attachment +upload_token+ names, for attaching. Core's
      # Attachment.find_by_token accepts any user's pending upload; here it
      # must be the caller's own, so a token learned from someone else's
      # transcript attaches nothing. One message for every miss.
      def pending!(user, upload_token)
        attachment = Attachment.find_by_token(upload_token.to_s.strip)
        return attachment if attachment && attachment.author_id == user.id

        raise ToolError, 'No pending upload of yours matches upload_token. Upload the file to a URL from ' \
                         'request_attachment_upload first; a token attaches one file, once.'
      end

      def max_bytes
        Setting.attachment_max_size.to_i.kilobytes
      end

      private

      # The permission core's own AttachmentsController#upload demands. Checked
      # against the role: an upload URL has no OAuth token to narrow it.
      def may_upload?(user)
        user.allowed_to?({ controller: 'attachments', action: 'upload' }, nil, global: true)
      end

      # Registered on use rather than at boot, so the limit also holds after
      # Token is reloaded in development. Token.destroy_expired reads it too.
      def register_token_action
        return if Token.actions.key?(TOKEN_ACTION)

        Token.add_action(TOKEN_ACTION, max_instances: MAX_PENDING_URLS, validity_time: VALIDITY)
      end
    end
  end
end
