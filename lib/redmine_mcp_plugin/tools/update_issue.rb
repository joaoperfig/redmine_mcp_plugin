# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Updates fields on an existing issue. Core's safe_attributes= applies the
    # user's per-field role and workflow rules; the explicit edit_issues check
    # keeps the tool out of projects where the caller cannot edit the issue.
    class UpdateIssue < Base
      tool_name 'update_issue'
      title 'Update issue'
      description 'Update fields on an existing issue, including its description. Omit a field to leave ' \
                  'it unchanged; include custom_fields to set custom fields. Set assigned_to to an empty ' \
                  'string or null to unassign.'
      permission :edit_issues
      write true
      destructive false
      input_schema(
        'type' => 'object',
        'properties' => {
          'issue_id' => { 'type' => 'integer', 'description' => 'Issue id.' },
          'subject' => { 'type' => 'string', 'description' => 'Issue subject.' },
          'description' => { 'type' => 'string',
                             'description' => 'Replacement issue description. Pass an empty string to clear it.' },
          'tracker' => { 'type' => 'string', 'description' => 'Tracker name. Must be available for the issue.' },
          'status' => { 'type' => 'string',
                        'description' => 'Status name. Must be a transition the workflow allows this user.' },
          'priority' => { 'type' => 'string', 'description' => 'Priority name.' },
          'assigned_to' => { 'type' => %w[string null],
                             'description' => 'Login of the user to assign to; an empty string or null unassigns.' },
          'custom_fields' => {
            'type' => 'array',
            'description' => 'Custom field values, each naming the field by id or name. Use ' \
                             'list_issue_custom_fields to see the fields, required flags and allowed values.',
            'items' => {
              'type' => 'object',
              'properties' => {
                'id' => { 'type' => 'integer', 'description' => 'Custom field id.' },
                'name' => { 'type' => 'string', 'description' => 'Custom field name.' },
                'value' => { 'type' => %w[string array], 'items' => { 'type' => 'string' },
                             'description' => 'The value, or the label of an allowed value. ' \
                                              'An array for multi-value fields.' }
              },
              'required' => %w[value],
              'additionalProperties' => false
            }
          }
        },
        'required' => %w[issue_id],
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        # Issue.visible checks roles only; Issue#visible? also applies the
        # token's scopes, so a token without view_issues cannot edit an issue,
        # or read back its fields, when it could not read that issue.
        issue = Issue.visible(user).find_by(id: arguments['issue_id'].to_i)
        raise ToolError, "No visible issue with id #{arguments['issue_id'].inspect}" unless issue&.visible?(user)

        authorize!(:edit_issues, issue.project)
        raise ToolError, "Issue ##{issue.id} is not editable" unless issue.attributes_editable?(user)

        attributes = {}
        attributes['subject'] = arguments['subject'].to_s if arguments.key?('subject')
        attributes['description'] = arguments['description'].to_s if arguments.key?('description')

        if (tracker_name = arguments['tracker'].presence)
          tracker = issue.allowed_target_trackers(user).find_by(name: tracker_name.to_s)
          if tracker.nil?
            raise ToolError, "Tracker #{tracker_name.inspect} is not available for issue ##{issue.id}"
          end

          attributes['tracker_id'] = tracker.id
        end

        if (priority_name = arguments['priority'].presence)
          priority = IssuePriority.active.find_by(name: priority_name.to_s)
          raise ToolError, "No active priority named #{priority_name.inspect}" if priority.nil?

          attributes['priority_id'] = priority.id
        end

        if (login = arguments['assigned_to'].presence)
          assignee = issue.project.assignable_users.find_by(login: login.to_s)
          raise ToolError, "#{login.inspect} is not an assignable user on #{issue.project.identifier}" if assignee.nil?

          attributes['assigned_to_id'] = assignee.id
        elsif arguments.key?('assigned_to')
          attributes['assigned_to_id'] = ''
        end

        # Core records field changes through the current journal; without it an
        # update leaves no history entry.
        issue.init_journal(user)
        issue.safe_attributes = attributes
        # Core silently drops a status the workflow does not allow, so check it
        # here; after the tracker is set, since the workflow depends on it.
        if (status_name = arguments['status'].presence)
          status = issue.new_statuses_allowed_to(user).detect { |s| s.name == status_name.to_s }
          if status.nil?
            raise ToolError, "Status #{status_name.inspect} is not an allowed transition for issue ##{issue.id}"
          end

          issue.safe_attributes = { 'status_id' => status.id }
        end
        # Resolve after the tracker is set: the settable fields depend on it.
        if arguments.key?('custom_fields')
          issue.safe_attributes = { 'custom_field_values' => IssueCustomFields.resolve(issue, user, arguments['custom_fields']) }
        end
        raise ToolError, "Could not update issue: #{issue.errors.full_messages.join('; ')}" unless issue.save

        {
          id: issue.id,
          subject: issue.subject,
          description: issue.description,
          project_identifier: issue.project.identifier,
          status: issue.status&.name,
          tracker: issue.tracker&.name,
          priority: issue.priority&.name,
          assigned_to: issue.assigned_to&.login,
          updated_on: iso(issue.updated_on),
          journal_id: issue.current_journal&.id,
          custom_fields: visible_custom_fields(issue)
        }
      end

      # Same visibility rule as get_issue: core hides fields the roles cannot see.
      def visible_custom_fields(issue)
        issue.visible_custom_field_values(user).map do |value|
          { id: value.custom_field_id, name: value.custom_field.name, value: value.value }
        end
      end
    end
  end
end
