# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class AddIssueNote < Base
      tool_name 'add_issue_note'
      title 'Add note to issue'
      description 'Append a note (comment) to an existing issue.'
      permission :add_issue_notes
      write true
      input_schema(
        'type' => 'object',
        'properties' => {
          'issue_id' => { 'type' => 'integer', 'description' => 'Issue id. Required.' },
          'id' => { 'type' => 'integer', 'description' => 'Deprecated alias for issue_id.' },
          'notes' => { 'type' => 'string', 'description' => 'The note text.' },
          'private' => { 'type' => 'boolean',
                         'description' => 'Mark the note private. Requires the set_notes_private permission.' }
        },
        # issue_id is not listed as required so that callers still sending the
        # old id argument keep working; #perform enforces one of the two.
        'required' => %w[notes],
        'additionalProperties' => false
      )

      def self.required_permissions(arguments = {})
        permissions = super
        arguments['private'] == true ? permissions + %i[set_notes_private] : permissions
      end

      private

      def perform(arguments)
        # Issue.visible checks roles only. Issue#visible? goes through
        # allowed_to?, so it also applies the token's scopes: a token without
        # view_issues cannot write to an issue it could not read. view_issues
        # cannot join required_permissions instead, because a write-tier
        # challenge must not carry a read scope.
        issue_id = arguments['issue_id'] || arguments['id']
        raise ToolError, 'issue_id is required' if issue_id.nil?

        issue = Issue.visible(user).find_by(id: issue_id.to_i)
        raise ToolError, "No visible issue with id #{issue_id.inspect}" unless issue&.visible?(user)

        authorize!(:add_issue_notes, issue.project)
        raise ToolError, 'notes must not be empty' if arguments['notes'].to_s.strip.empty?

        # Issue delegates private_notes= to current_journal with allow_nil, so
        # initialize the journal first or the private flag is silently dropped.
        issue.init_journal(user, arguments['notes'].to_s)

        if arguments['private']
          authorize!(:set_notes_private, issue.project)
          issue.private_notes = true
        end
        raise ToolError, "Could not add note: #{issue.errors.full_messages.join('; ')}" unless issue.save

        { issue_id: issue.id, journal_id: issue.current_journal&.id, created_on: iso(issue.current_journal&.created_on) }
      end
    end
  end
end
