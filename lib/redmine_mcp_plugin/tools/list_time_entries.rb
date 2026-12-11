# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class ListTimeEntries < Base
      tool_name 'list_time_entries'
      title 'List time entries'
      description 'List time entries visible across all projects, or for one project tree or ' \
                  'issue, optionally filtered by user, activity or spent-on date range.'
      permission :view_time_entries
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id. Includes descendant ' \
                                          'projects by default. Omit project and issue_id to search ' \
                                          'all visible projects.' },
          'include_subprojects' => { 'type' => 'boolean', 'default' => true,
                                     'description' => 'When project is given, include entries in ' \
                                                      'descendant projects. Defaults to true, ' \
                                                      'matching Redmine. Has no effect without project.' },
          'issue_id' => { 'type' => 'integer',
                          'description' => 'Issue id. Resolves the project and restricts results ' \
                                           'to that issue.' },
          'user_id' => { 'type' => 'integer',
                         'description' => 'Only entries logged for this user id.' },
          'activity_id' => { 'type' => 'integer',
                             'description' => 'Only entries using this time entry activity id.' },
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

        scope =
          if project
            unless project.module_enabled?(:time_tracking)
              raise ToolError, "The time tracking module is not enabled for project #{project.identifier}"
            end

            authorize!(:view_time_entries, project)
            TimeEntry.visible(user, project: project,
                              with_subprojects: include_subprojects?(arguments))
          else
            TimeEntry.visible(user)
          end

        scope = scope.where(issue_id: issue.id) if issue
        scope = scope.where(user_id: arguments['user_id'].to_i) if arguments['user_id'].present?
        scope = scope.where(activity_id: arguments['activity_id'].to_i) if arguments['activity_id'].present?
        scope = apply_date_range(scope, arguments)

        limit       = limit_for(arguments)
        offset      = offset_for(arguments)
        total       = scope.count
        total_hours = scope.sum(:hours).to_f
        rows        = scope.includes(:project, :user, :activity, :issue, :custom_values)
                            .order(spent_on: :desc, id: :desc)
                            .offset(offset).limit(limit)
                            .map { |entry| summarise(entry) }

        paged(total: total, offset: offset, key: :time_entries, rows: rows)
          .merge(total_hours: total_hours)
      end

      # An issue carries its project, so a caller can pass only issue_id. Passing
      # both checks that they agree instead of silently listing against one. With
      # no project or issue, the visible scope spans every project the caller can
      # read, which is Redmine's top-level time entry listing.
      def resolve_context(arguments)
        issue = visible_issue(arguments['issue_id']) if arguments['issue_id'].present?
        project = fetch_project(arguments['project']) if arguments['project'].present?

        if project && issue && !issue_in_project_scope?(issue, project, arguments)
          raise ToolError, "Issue #{issue.id} is not in project #{project.identifier}"
        end

        project ||= issue&.project
        [project, issue]
      end

      def visible_issue(identifier)
        issue = Issue.visible(user).find_by(id: identifier.to_i)
        raise ToolError, "No visible issue with id #{identifier.inspect}" unless issue&.visible?(user)

        issue
      end

      def issue_in_project_scope?(issue, project, arguments)
        return issue.project_id == project.id unless include_subprojects?(arguments)

        project.self_and_descendants.where(id: issue.project_id).exists?
      end

      def include_subprojects?(arguments)
        value = arguments['include_subprojects']
        value.nil? ? true : value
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
          updated_on: iso(entry.updated_on),
          custom_fields: custom_fields(entry)
        }
      end

      # Same shape as log_time's response; core hides fields the roles cannot see.
      def custom_fields(entry)
        entry.visible_custom_field_values(user).map do |value|
          { id: value.custom_field_id, name: value.custom_field.name, value: value.value }
        end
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
