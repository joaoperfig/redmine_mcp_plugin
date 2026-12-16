# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    # Discovery for the principals an issue can be assigned to. It reads the
    # same project-scoped authority core's issue form uses, so groups appear only
    # when group assignment is enabled and tracker-specific roles are honored.
    # Issue authors and current assignees are also assignable even when they are
    # not project members, but they can only be known from an issue; this tool
    # reports the project-level set.
    class ListAssignablePrincipals < Base
      tool_name 'list_assignable_principals'
      title 'List assignable users and groups'
      description 'List the users and groups that issues in a project can be assigned to, optionally ' \
                  'for one tracker. Use the returned id, login, or name with create_issue or update_issue.'
      permission :view_issues
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id.' },
          'tracker' => { 'type' => %w[string integer],
                         'description' => 'Tracker name or id. Narrows the result to roles that can view ' \
                                          'issues with this tracker.' },
          'name' => { 'type' => 'string',
                      'description' => 'Case-insensitive substring of a displayed name or user login.' },
          'offset' => { 'type' => 'integer', 'minimum' => 0,
                        'description' => 'Rows to skip, for paging past the server cap. Defaults to 0.' },
          'limit' => { 'type' => 'integer', 'minimum' => 1 }
        },
        'required' => %w[project],
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        project = fetch_project(arguments['project'])
        authorize!(:view_issues, project)
        tracker = resolve_tracker(project, arguments['tracker'])

        principals = project.assignable_users(tracker).to_a
        principals = filter_by_name(principals, arguments['name'])
        total = principals.size
        offset = offset_for(arguments)
        rows = (principals.slice(offset, limit_for(arguments)) || []).map { |principal| describe(principal) }
        paged(total: total, offset: offset, key: :principals, rows: rows)
      end

      def resolve_tracker(project, reference)
        return nil if reference.blank?

        tracker = if reference.is_a?(Integer)
                    project.trackers.find_by(id: reference)
                  else
                    project.trackers.find_by(name: reference.to_s)
                  end
        raise ToolError, "Project #{project.identifier} has no tracker matching #{reference.inspect}" if tracker.nil?

        tracker
      end

      # Filtered after loading because User#name follows Setting.user_format,
      # which SQL cannot reproduce. The assignable set is project-sized.
      def filter_by_name(principals, needle)
        return principals if needle.blank?

        pattern = needle.to_s.downcase
        principals.select do |principal|
          principal.name.to_s.downcase.include?(pattern) ||
            (principal.is_a?(User) && principal.login.to_s.downcase.include?(pattern))
        end
      end

      def describe(principal)
        reference = { id: principal.id, name: principal.name,
                      type: principal.is_a?(Group) ? 'Group' : 'User' }
        reference[:login] = principal.login if principal.is_a?(User)
        reference
      end
    end
  end
end
