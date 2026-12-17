# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Issues a single-use upload URL, so a file reaches Redmine over HTTP
    # instead of as base64 the model would have to write out byte by byte. The
    # declared permission and its alternatives only keep the tool away from
    # callers who could attach nothing; add_issue_attachment and
    # add_wiki_page_attachment authorize the attaching itself.
    class RequestAttachmentUpload < Base
      tool_name 'request_attachment_upload'
      title 'Request attachment upload'
      description 'Get a single-use URL for uploading one local file, of any type, so that it can be ' \
                  'attached to an issue or wiki page. Send the file to upload_url as the multipart form ' \
                  "field \"#{Uploads::FORM_FIELD}\", for example with curl -F " \
                  "'#{Uploads::FORM_FIELD}=@/path/to/file' '<upload_url>'. The JSON response has an " \
                  'upload_token; pass it to add_issue_attachment or add_wiki_page_attachment. The URL ' \
                  "takes one request and expires after #{Uploads::VALIDITY.in_minutes.to_i} minutes. Needs a " \
                  'client that can make HTTP requests itself, such as a coding agent with a shell.'
      permission :add_issue_notes
      permission_alternatives add_issue_notes: %i[edit_issues edit_own_issues edit_wiki_pages]
      write true
      destructive false
      input_schema('type' => 'object', 'additionalProperties' => false)

      private

      def perform(_arguments)
        upload = Uploads.issue(user)
        {
          upload_url: upload.url,
          expires_at: iso(upload.expires_at),
          form_field: Uploads::FORM_FIELD,
          max_bytes: Uploads.max_bytes,
          example: "curl -sS -F '#{Uploads::FORM_FIELD}=@/path/to/file' '#{upload.url}'"
        }
      end
    end
  end
end
