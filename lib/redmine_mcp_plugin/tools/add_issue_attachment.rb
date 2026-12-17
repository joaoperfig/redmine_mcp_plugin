# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Attaches a pending upload to an issue. Core records the new file in the
    # issue's history, as it does for a file added through the web form.
    class AddIssueAttachment < Base
      tool_name 'add_issue_attachment'
      title 'Add attachment to issue'
      description 'Attach an uploaded file to an existing issue. Upload the file first with ' \
                  'request_attachment_upload, then pass the upload_token from the upload response.'
      permission :add_issue_notes
      permission_alternatives add_issue_notes: %i[edit_issues edit_own_issues]
      write true
      destructive false
      input_schema(
        'type' => 'object',
        'properties' => {
          'issue_id' => { 'type' => 'integer', 'description' => 'Issue id.' },
          'upload_token' => { 'type' => 'string',
                              'description' => 'The upload_token returned when the file was uploaded.' },
          'description' => { 'type' => 'string',
                             'description' => 'Optional description shown next to the file (maximum 255 characters).' }
        },
        'required' => %w[issue_id upload_token],
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        # Issue.visible checks roles only; Issue#visible? also applies the
        # token's scopes, so a token without view_issues cannot write to an
        # issue it could not read.
        issue = Issue.visible(user).find_by(id: arguments['issue_id'].to_i)
        raise ToolError, "No visible issue with id #{arguments['issue_id'].inspect}" unless issue&.visible?(user)
        raise ToolError, 'You do not have permission to do that' unless addable?(issue)

        attachment = Uploads.pending!(user, arguments['upload_token'])
        issue.init_journal(user)
        result = issue.save_attachments(
          [{ 'token' => attachment.token, 'description' => arguments['description'].to_s }], user
        )
        errors = result[:unsaved].flat_map { |unsaved| unsaved.errors.full_messages }
        errors = issue.errors.full_messages if errors.empty? && !issue.save
        raise ToolError, "Could not add attachment: #{errors.join('; ')}" if errors.any?

        { issue_id: issue.id, journal_id: issue.current_journal&.id,
          attachment: attachment_metadata(attachment.reload) }
      end

      # Core's Issue#attachments_addable? is "may edit, or may add a note", but
      # reads roles only. Each half is repeated here with allowed_to?, which
      # also applies the token's scopes.
      def addable?(issue)
        (user.allowed_to?(:add_issue_notes, issue.project) && issue.notes_addable?(user)) ||
          IssueFields.editable?(issue, user)
      end
    end
  end
end
