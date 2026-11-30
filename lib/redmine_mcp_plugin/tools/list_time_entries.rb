# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class ListTimeEntries < Base
      tool_name 'list_time_entries'
      title 'List time entries'
      description 'List time entries logged against a visible project or issue, optionally ' \
                  'filtered by user or spent-on date range.'
      permission :view_time_entries
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id. Use either ' \
                                          'project or issue_id; omit it when issue_id is supplied.' },
          'issue_id' => { 'type' => 'integer',
                          'description' => 'Issue id. Resolves the project and restricts results ' \
                                           'to that issue. Use either project or issue_id.' },
          'user_id' => { 'type' => 'integer',
                         'description' => 'Only entries logged for this user id.' },
          'spent_on_from' => { 'type' => 'string', 'format' => 'date',
                               'description' => 'Only entries spent on or after this ISO-8601 date.' },
          'spent_on_to' => { 'type' => 'string', 'format' => 'date',
                             'description' => 'Only entries spent on or before this ISO-8601 date.' },
          'offset' => { 'type' => 'integer', 'minimum' => 0,
                        'description' => 'Rows to skip, for paging past the server cap. Defaults to 0.' },
          'limit' => { 'type' => 'integer', 'minimum' => 1,
                       'description' => 'Maximum time entries to return.' }
        },
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        project, issue = resolve_context(arguments)
        unless project.module_enabled?(:time_tracking)
          raise ToolError, "The time tracking module is not enabled for project #{project.identifier}"
        end

        authorize!(:view_time_entries, project)

        scope = TimeEntry.visible(user).where(time_entries: { project_id: project.id })
        scope = scope.where(issue_id: issue.id) if issue
        scope = scope.where(user_id: arguments['user_id'].to_i) if arguments['user_id'].present?
        scope = apply_date_range(scope, arguments)

        limit  = limit_for(arguments)
        offset = offset_for(arguments)
        total  = scope.count
        rows   = scope.includes(:project, :user, :activity, :issue)
                      .order(spent_on: :desc, id: :desc)
                      .offset(offset).limit(limit)
                      .map { |entry| summarise(entry) }

        paged(total: total, offset: offset, key: :time_entries, rows: rows)
      end

      # An issue carries its project, so a caller can pass only issue_id. Passing
      # both checks that they agree instead of silently listing against one.
      def resolve_context(arguments)
        issue = visible_issue(arguments['issue_id']) if arguments['issue_id'].present?
        project = fetch_project(arguments['project']) if arguments['project'].present?

        if project && issue && issue.project_id != project.id
          raise ToolError, "Issue #{issue.id} is not in project #{project.identifier}"
        end

        project ||= issue&.project
        if project.nil?
          raise ToolError, 'Provide project or issue_id to list time entries'
        end

        [project, issue]
      end

      def visible_issue(identifier)
        issue = Issue.visible(user).find_by(id: identifier.to_i)
        raise ToolError, "No visible issue with id #{identifier.inspect}" unless issue&.visible?(user)

        issue
      end

      def apply_date_range(scope, arguments)
        if (from = arguments['spent_on_from'].presence)
          scope = scope.where('time_entries.spent_on >= ?', parse_date(from, 'spent_on_from'))
        end
        if (to = arguments['spent_on_to'].presence)
          scope = scope.where('time_entries.spent_on <= ?', parse_date(to, 'spent_on_to'))
        end

        scope
      end

      def parse_date(value, field)
        Date.iso8601(value.to_s)
      rescue ArgumentError
        raise ToolError, "#{field} must be an ISO-8601 date, got #{value.inspect}"
      end

      def summarise(entry)
        {
          id: entry.id,
          project: {
            id: entry.project_id,
            identifier: entry.project&.identifier,
            name: entry.project&.name
          },
          issue: issue_ref(entry.issue),
          user: identity(entry.user),
          activity: { id: entry.activity_id, name: entry.activity&.name },
          hours: entry.hours.to_f,
          comments: entry.comments.presence,
          spent_on: entry.spent_on&.iso8601,
          created_on: iso(entry.created_on),
          updated_on: iso(entry.updated_on)
        }
      end

      # TimeEntry.visible applies project and role-level time-entry visibility,
      # but it does not filter by issue visibility. A visible project entry can
      # still point at an issue the caller may not read, so omit that issue's id
      # and subject from the payload.
      def issue_ref(issue)
        return nil unless issue&.visible?(user)

        { id: issue.id, subject: issue.subject }
      end
    end
  end
end
