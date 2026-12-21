# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Updates fields on an existing issue, optionally with a note in the same
    # journal entry. Core's safe_attributes= applies the user's per-field role
    # and workflow rules; IssueFields.editable? keeps the tool to issues the
    # caller may edit, through edit_issues or, on their own issues,
    # edit_own_issues.
    class UpdateIssue < Base
      tool_name 'update_issue'
      title 'Update issue'
      description 'Update fields on an existing issue, optionally adding a note in the same change. Omit a ' \
                  'field to leave it unchanged. Set assigned_to to an empty string or null to unassign. ' \
                  'Use list_issue_custom_fields with issue_id to see the custom fields you can set.'
      permission :edit_issues
      permission_alternatives edit_issues: %i[edit_own_issues]
      write true
      destructive false
      input_schema(
        'type' => 'object',
        'properties' => {
          'issue_id' => { 'type' => 'integer', 'description' => 'Issue id.' },
          'status' => { 'type' => 'string',
                        'description' => 'Status name. Must be a transition the workflow allows this user.' }
        }.merge(IssueFields::PROPERTIES).merge(
          'notes' => { 'type' => 'string',
                       'description' => 'A note to add in the same change. Requires the add_issue_notes permission.' },
          'private_notes' => { 'type' => 'boolean',
                               'description' => 'Mark the note private. Requires the set_notes_private permission.' }
        ),
        'required' => %w[issue_id],
        'additionalProperties' => false
      )

      # A note and a parent need their own permissions on top of editing, so
      # the HTTP gate can challenge for the whole operation before the body
      # runs.
      def self.required_permissions(arguments = {})
        permissions = super
        permissions += %i[add_issue_notes] if arguments['notes'].to_s.strip.present?
        permissions += %i[set_notes_private] if arguments['private_notes'] == true
        permissions + IssueFields.required_permissions(arguments)
      end

      private

      def perform(arguments)
        # Issue.visible checks roles only; Issue#visible? also applies the
        # token's scopes, so a token without view_issues cannot edit an issue,
        # or read back its fields, when it could not read that issue.
        issue = Issue.visible(user).find_by(id: arguments['issue_id'].to_i)
        raise ToolError, "No visible issue with id #{arguments['issue_id'].inspect}" unless issue&.visible?(user)
        raise ToolError, 'You do not have permission to do that' unless IssueFields.editable?(issue, user)

        notes = arguments['notes'].to_s
        check_note_permissions(issue, notes, arguments['private_notes'] == true)

        # Core records field changes and the note through the current journal;
        # without it an update leaves no history entry.
        issue.init_journal(user, notes.strip.empty? ? '' : notes)
        issue.private_notes = true if arguments['private_notes'] == true
        IssueFields.apply(issue, user, arguments)
        raise ToolError, "Could not update issue: #{issue.errors.full_messages.join('; ')}" unless issue.save

        IssueFields.summary(issue, user).merge(journal_id: issue.current_journal&.id)
      end

      # notes_addable? applies the role's per-tracker rule; authorize! applies
      # the token's scopes.
      def check_note_permissions(issue, notes, private_note)
        if notes.strip.empty?
          raise ToolError, 'private_notes needs a note' if private_note

          return
        end

        authorize!(:add_issue_notes, issue.project)
        raise ToolError, 'You do not have permission to do that' unless issue.notes_addable?(user)

        authorize!(:set_notes_private, issue.project) if private_note
      end
    end
  end
end
