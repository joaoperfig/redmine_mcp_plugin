# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class SearchIssues < Base
      tool_name 'search_issues'
      title 'Search issues'
      description 'Search issues visible to the authenticated user. All filters are optional ' \
                  'and are combined with AND. Returns newest-updated first.'
      permission :view_issues
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Restrict to one project (identifier or numeric id).' },
          'query' => { 'type' => 'string', 'description' => 'Case-insensitive substring matched against subject and description.' },
          'search_notes' => { 'type' => 'boolean',
                              'description' => 'Also match query against the notes you can read. Defaults to false.' },
          'status' => { 'type' => 'string', 'enum' => %w[open closed all],
                        'description' => 'Issue status filter. Defaults to open, or to all when status_id is given.' },
          'status_id' => { 'type' => 'integer',
                           'description' => 'Only issues in this status; ids come from list_statuses.' },
          'tracker' => { 'type' => 'string', 'description' => 'Tracker name, e.g. Bug.' },
          'assigned_to_me' => { 'type' => 'boolean', 'description' => 'Only issues assigned to the authenticated user.' },
          'assigned_to_id' => { 'type' => 'integer',
                                'description' => 'Only issues assigned to this user or group id (see list_users).' },
          'assigned_to' => { 'type' => %w[string integer],
                             'description' => 'Only issues assigned to this user or group: an id, a user ' \
                                              'login, a user display name, or a group name.' },
          'custom_fields' => {
            'type' => 'array',
            'description' => 'Only issues whose custom field matches, each naming the field by id or name. ' \
                             'Only fields marked as filters in Redmine can be searched.',
            'items' => {
              'type' => 'object',
              'properties' => {
                'id' => { 'type' => 'integer', 'description' => 'Custom field id.' },
                'name' => { 'type' => 'string', 'description' => 'Custom field name.' },
                'value' => { 'type' => %w[string array], 'items' => { 'type' => 'string' },
                             'description' => 'Exact value to match, or an array matching any of them. ' \
                                              'Key/value list fields also accept the option label, and ' \
                                              'boolean fields true or false.' }
              },
              'required' => %w[value],
              'additionalProperties' => false
            }
          },
          'fixed_version_id' => { 'type' => 'integer', 'description' => 'Only issues targeting this version id.' },
          'author_id' => { 'type' => 'integer', 'description' => 'Only issues created by this user id.' },
          'category_id' => { 'type' => 'integer', 'description' => 'Only issues in this category id.' },
          'updated_since' => { 'type' => 'string', 'format' => 'date',
                               'description' => 'Only issues updated on or after this ISO-8601 date.' },
          'created_from' => { 'type' => 'string', 'format' => 'date',
                              'description' => 'Only issues created on or after this ISO-8601 date.' },
          'created_to' => { 'type' => 'string', 'format' => 'date',
                            'description' => 'Only issues created on or before this ISO-8601 date.' },
          'sort' => { 'type' => 'string',
                      'enum' => %w[updated_on updated_on:desc created_on created_on:desc id id:desc],
                      'description' => 'Result order. Defaults to updated_on:desc.' },
          'offset' => { 'type' => 'integer', 'minimum' => 0,
                        'description' => 'Rows to skip, for paging past the server cap. Defaults to 0.' },
          'limit' => { 'type' => 'integer', 'minimum' => 1, 'description' => 'Maximum issues to return.' }
        },
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        scope = Issue.visible(user)
                     .includes(:project, :tracker, :status, :priority, :author, :assigned_to, :category, :fixed_version)

        if (identifier = arguments['project'].presence)
          project = fetch_project(identifier)
          # .visible filters by role but not by a narrowed OAuth scope.
          authorize!(:view_issues, project)
          scope = scope.where(project_id: project.id)
        end

        # A specific status would contradict the default open filter when it
        # is a closed one, so status_id alone searches every status.
        status_filter = arguments['status'].presence&.to_s
        status_filter ||= 'all' if arguments['status_id'].present?
        scope =
          case status_filter
          when 'closed' then scope.joins(:status).where(issue_statuses: { is_closed: true })
          when 'all'    then scope
          else scope.open
          end
        scope = scope.where(status_id: arguments['status_id'].to_i) if arguments['status_id'].present?

        if (needle = arguments['query'].presence)
          scope = scope.merge(text_matches(needle.to_s, arguments['search_notes'] == true))
        end

        if (tracker_name = arguments['tracker'].presence)
          tracker = Tracker.find_by(name: tracker_name.to_s)
          raise ToolError, "No tracker named #{tracker_name.inspect}" if tracker.nil?

          scope = scope.where(tracker_id: tracker.id)
        end

        scope = scope.where(assigned_to_id: user.id) if arguments['assigned_to_me']
        scope = scope.where(assigned_to_id: arguments['assigned_to_id'].to_i) if arguments['assigned_to_id'].present?
        if (reference = arguments['assigned_to'].presence)
          # Filter read-side, so issues stay findable after a principal stops
          # being assignable; only visibility gates the lookup.
          id = IssueFields.principal_id(reference, Principal.visible(user).where(type: %w[User Group]))
          raise ToolError, "#{reference.inspect} is not a visible user or group" if id.nil?

          scope = scope.where(assigned_to_id: id)
        end
        Array(arguments['custom_fields']).each { |entry| scope = custom_field_match(scope, entry) }
        scope = scope.where(fixed_version_id: arguments['fixed_version_id'].to_i) if arguments['fixed_version_id'].present?
        scope = scope.where(author_id: arguments['author_id'].to_i) if arguments['author_id'].present?
        scope = scope.where(category_id: arguments['category_id'].to_i) if arguments['category_id'].present?

        if (since = arguments['updated_since'].presence)
          scope = scope.where('issues.updated_on >= ?', parse_date(since, 'updated_since').beginning_of_day)
        end
        if (from = arguments['created_from'].presence)
          scope = scope.where('issues.created_on >= ?', parse_date(from, 'created_from').beginning_of_day)
        end
        if (to = arguments['created_to'].presence)
          scope = scope.where('issues.created_on <= ?', parse_date(to, 'created_to').end_of_day)
        end

        limit  = limit_for(arguments)
        offset = offset_for(arguments)
        rows   = scope.reorder(order_for(arguments['sort'])).offset(offset).limit(limit)
                      .map { |issue| summarise(issue) }
        paged(total: scope.count, offset: offset, key: :issues, rows: rows)
      end

      # Issues whose subject or description contains +needle+, or, with
      # +notes+, one of their notes the caller may read. Journal.visible
      # applies the private-notes rule from roles only, so a token without the
      # view_private_notes scope is held to public notes and its own.
      def text_matches(needle, notes)
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(needle)}%"
        matches = Issue.where('LOWER(issues.subject) LIKE LOWER(:p) OR LOWER(issues.description) LIKE LOWER(:p)',
                              p: pattern)
        return matches unless notes

        journals = Journal.visible(user).where(journalized_type: 'Issue')
                          .where('LOWER(journals.notes) LIKE LOWER(?)', pattern)
        unless user.allowed_to?(:view_private_notes, nil, global: true)
          journals = journals.where('journals.private_notes = ? OR journals.user_id = ?', false, user.id)
        end
        matches.or(Issue.where(id: journals.select(:journalized_id)))
      end

      # Follows core's issue query: only fields marked as filters that the
      # caller can see, and only in projects, trackers and issues where the
      # field is visible to them. A hidden field gets the same error as a
      # missing one, so the message cannot confirm it exists.
      def custom_field_match(scope, entry)
        field = filter_field(entry)
        values = Array(entry['value']).flat_map { |value| stored_values(field, value) }.uniq
        matching = CustomValue.where(customized_type: 'Issue', custom_field_id: field.id, value: values)
        scope.where(id: matching.select(:customized_id))
             .where(field.visibility_by_project_condition(nil, user))
      end

      def filter_field(entry)
        id = entry['id']
        name = entry['name'].presence
        raise ToolError, 'Each custom field filter needs exactly one of id or name' if id.nil? == name.nil?

        fields = IssueCustomField.visible(user).where(is_filter: true)
        field = id.nil? ? fields.find_by(name: name.to_s) : fields.find_by(id: id.to_i)
        raise ToolError, "No searchable custom field #{(id || name).inspect}" if field.nil?

        field
      end

      # Core stores booleans as 1/0 and key/value options by id, so a label is
      # also matched through its stored value.
      def stored_values(field, value)
        text = value.to_s
        case field.field_format
        when 'bool'
          { 'true' => '1', 'false' => '0' }.fetch(text.downcase, text).then { |stored| [stored] }
        when 'enumeration'
          [text, *field.enumerations.where(name: text).pluck(:id).map(&:to_s)]
        else
          [text]
        end
      end

      def parse_date(value, field)
        Date.iso8601(value.to_s)
      rescue ArgumentError
        raise ToolError, "#{field} must be an ISO-8601 date, got #{value.inspect}"
      end

      def order_for(sort)
        case sort.presence&.to_s
        when 'updated_on'      then { updated_on: :asc }
        when 'created_on'      then { created_on: :asc }
        when 'created_on:desc' then { created_on: :desc }
        when 'id'              then { id: :asc }
        when 'id:desc'         then { id: :desc }
        else { updated_on: :desc }
        end
      end

      def summarise(issue)
        {
          id: issue.id,
          subject: issue.subject,
          project: issue.project&.name,
          project_identifier: issue.project&.identifier,
          tracker: issue.tracker&.name,
          status: issue.status&.name,
          priority: issue.priority&.name,
          author: identity(issue.author),
          assigned_to: identity(issue.assigned_to),
          category: issue.category&.name,
          fixed_version: issue.fixed_version&.name,
          done_ratio: issue.done_ratio,
          created_on: iso(issue.created_on),
          updated_on: iso(issue.updated_on)
        }
      end
    end
  end
end
