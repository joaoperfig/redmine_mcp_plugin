# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class CreateIssue < Base
      tool_name 'create_issue'
      title 'Create issue'
      description 'Create a new issue in a project. Use list_issue_custom_fields to see the custom fields ' \
                  'you can set.'
      permission :add_issues
      write true
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id.' }
        }.merge(IssueFields::PROPERTIES),
        'required' => %w[project subject],
        'additionalProperties' => false
      )

      # A parent needs manage_subtasks on top of add_issues, so the HTTP gate
      # can challenge for it before the issue is created.
      def self.required_permissions(arguments = {})
        super + IssueFields.required_permissions(arguments)
      end

      private

      def perform(arguments)
        project = fetch_project(arguments['project'])
        authorize!(:add_issues, project)

        issue = Issue.new(project: project, author: user)
        IssueFields.apply(issue, user, arguments)
        raise ToolError, "Could not create issue: #{issue.errors.full_messages.join('; ')}" unless issue.save

        IssueFields.summary(issue, user)
      end
    end
  end
end
