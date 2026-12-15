# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class ListIssueCustomFields < Base
      tool_name 'list_issue_custom_fields'
      title 'List issue custom fields'
      description 'List the custom fields you can set, with their required flag and allowed values. Pass ' \
                  'project to see the fields for a new issue (for create_issue), or issue_id to see the ' \
                  'fields you can change on that issue (for update_issue). Pass the result to those tools ' \
                  'as custom_fields.'
      # A read tool must declare a read-tier permission: the HTTP gate builds a
      # read step-up challenge from it, and ScopeChallenge refuses to put a
      # write scope such as add_issues in one. add_issues and the edit
      # permissions are checked in #perform instead, where a token without them
      # gets a tool error.
      permission :view_issues
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id, for a new issue.' },
          'issue_id' => { 'type' => 'integer',
                          'description' => 'Id of an existing issue you can edit. Takes precedence over project.' },
          'tracker' => { 'type' => 'string',
                         'description' => 'Tracker name. For a new issue, defaults to the first tracker of the ' \
                                          'project; for an existing issue, describes the fields after moving ' \
                                          'it to this tracker.' },
          'status' => { 'type' => 'string',
                        'description' => 'Existing issues only: describes the fields after this status ' \
                                         'change, since the workflow can make fields required or read-only.' }
        },
        'additionalProperties' => false
      )

      # Whichever permission lets the caller set custom fields: adding issues,
      # or editing them.
      EDITING_PERMISSIONS = [%i[add_issues], %i[edit_issues], %i[edit_own_issues]].freeze

      # #perform refuses unless the caller may add or edit issues, so offer the
      # tool only where that can succeed: some role grants one of them, and an
      # OAuth token holds the scope or a new sign-in would request it. In
      # read-only mode sign-in asks for read scopes only, so tokens issued then
      # never see a tool that would always refuse them.
      def self.available_to?(user, oauth_scopes:)
        super && EDITING_PERMISSIONS.any? do |permissions|
          ScopeChallenge.obtainable?(oauth_scopes, permissions) &&
            role_allows?(user, oauth_scopes: oauth_scopes, permissions: permissions)
        end
      end

      private

      def perform(arguments)
        if arguments['issue_id'].present?
          existing_issue_fields(arguments)
        elsif arguments['project'].present?
          new_issue_fields(arguments)
        else
          raise ToolError, 'Pass project for a new issue or issue_id for an existing one'
        end
      end

      def new_issue_fields(arguments)
        project = fetch_project(arguments['project'])
        authorize!(:add_issues, project)

        tracker = IssueCustomFields.tracker_for(project, arguments['tracker'])
        issue = IssueCustomFields.new_issue(project, tracker, user)

        { project_identifier: project.identifier, tracker: tracker.name,
          custom_fields: IssueCustomFields.describe(issue, user) }
      end

      # Works on the loaded issue without saving it: the tracker and status are
      # changed in memory only, to describe the fields as update_issue would
      # see them after the same change.
      def existing_issue_fields(arguments)
        issue = Issue.visible(user).find_by(id: arguments['issue_id'].to_i)
        raise ToolError, "No visible issue with id #{arguments['issue_id'].inspect}" unless issue&.visible?(user)
        raise ToolError, 'You do not have permission to do that' unless IssueFields.editable?(issue, user)

        if (name = arguments['tracker'].presence)
          tracker = issue.allowed_target_trackers(user).find_by(name: name.to_s)
          raise ToolError, "Tracker #{name.inspect} is not available for this issue" if tracker.nil?

          issue.tracker = tracker
        end
        if (name = arguments['status'].presence)
          status = issue.new_statuses_allowed_to(user).detect { |s| s.name == name.to_s }
          raise ToolError, "Status #{name.inspect} is not an allowed transition for issue ##{issue.id}" if status.nil?

          issue.status = status
        end

        { issue_id: issue.id, project_identifier: issue.project.identifier, tracker: issue.tracker.name,
          status: issue.status.name, custom_fields: IssueCustomFields.describe(issue, user) }
      end
    end
  end
end
