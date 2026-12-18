# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Replaces an existing note owned by the authenticated user. Core's
    # Journal#editable_by? also allows edit_issue_notes to change other users'
    # notes, so this tool enforces ownership to stay within its narrower
    # edit_own_issue_notes permission.
    class EditOwnIssueNote < Base
      tool_name 'edit_own_issue_note'
      title 'Edit own issue note'
      description 'Replace the text of a note you wrote on an issue, and optionally change its private flag.'
      permission :edit_own_issue_notes
      write true
      destructive false
      input_schema(
        'type' => 'object',
        'properties' => {
          'journal_id' => { 'type' => 'integer',
                            'description' => 'Journal id from get_issue or add_issue_note.' },
          'notes' => { 'type' => 'string', 'description' => 'The replacement note text.' },
          'private' => { 'type' => 'boolean',
                         'description' => 'Set or clear the private flag. Requires the set_notes_private permission.' }
        },
        'required' => %w[journal_id notes],
        'additionalProperties' => false
      )

      # Toggling either direction needs set_notes_private. Omitting the key leaves
      # the note's current visibility unchanged.
      def self.required_permissions(arguments = {})
        permissions = super
        arguments.key?('private') ? permissions + [:set_notes_private] : permissions
      end

      private

      def perform(arguments)
        journal = Journal.visible(user).find_by(id: arguments['journal_id'].to_i)
        raise ToolError, "No visible issue note with id #{arguments['journal_id'].inspect}" if journal.nil?
        raise ToolError, "Journal #{journal.id} has no note text" if journal.notes.blank?
        raise ToolError, 'You can only edit your own notes' unless journal.user_id == user.id

        authorize!(:edit_own_issue_notes, journal.project)
        raise ToolError, 'notes must not be empty' if arguments['notes'].to_s.strip.empty?

        if arguments.key?('private')
          authorize!(:set_notes_private, journal.project)
          journal.private_notes = arguments['private']
        end

        journal.notes = arguments['notes'].to_s
        journal.updated_by = user
        raise ToolError, "Could not edit note: #{journal.errors.full_messages.join('; ')}" unless journal.save

        {
          journal_id: journal.id,
          issue_id: journal.journalized_id,
          notes: journal.notes,
          private_notes: journal.private_notes?,
          updated_on: iso(journal.updated_on)
        }
      end
    end
  end
end
