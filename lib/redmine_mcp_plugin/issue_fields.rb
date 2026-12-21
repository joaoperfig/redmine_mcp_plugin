# frozen_string_literal: true

module RedmineMcpPlugin
  # Applies create_issue and update_issue arguments to an issue.
  #
  # Names are resolved to ids here so a caller gets a specific error, then
  # core's safe_attributes= applies the user's role, tracker and workflow rules.
  # A field the caller names but may not set is refused instead of being
  # silently dropped, which is what safe_attributes= alone would do: a model
  # would otherwise report a change that never happened.
  module IssueFields
    CUSTOM_FIELDS_PROPERTY = {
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
    }.freeze

    # Input properties shared by create_issue and update_issue. For fields that
    # accept null, null clears the value on update and is the same as omitting
    # the field on create.
    PROPERTIES = {
      'subject' => { 'type' => 'string', 'description' => 'Issue subject.' },
      'description' => { 'type' => 'string', 'description' => 'Issue description. An empty string clears it.' },
      'tracker' => { 'type' => 'string', 'description' => 'Tracker name. Must be available to you in the project.' },
      'priority' => { 'type' => 'string', 'description' => 'Priority name.' },
      'assigned_to' => { 'type' => %w[string integer null],
                         'description' => 'Who to assign the issue to: a user or group id, a user login, or a ' \
                                          'group name. Groups need group assignment enabled in Redmine. An ' \
                                          'empty string or null unassigns.' },
      'start_date' => { 'type' => %w[string null], 'description' => 'Start date as YYYY-MM-DD; null clears it.' },
      'due_date' => { 'type' => %w[string null], 'description' => 'Due date as YYYY-MM-DD; null clears it.' },
      'done_ratio' => { 'type' => 'integer', 'minimum' => 0, 'maximum' => 100,
                        'description' => 'Percent done, 0 to 100.' },
      'estimated_hours' => { 'type' => %w[number null], 'minimum' => 0,
                             'description' => 'Estimated hours; null clears it.' },
      'category' => { 'type' => %w[string integer null],
                      'description' => 'Issue category name or id from get_project; null clears it.' },
      'fixed_version' => { 'type' => %w[string integer null],
                           'description' => 'Target version name or id. It must be open and available to the ' \
                                            "issue's project (see list_versions); null clears it." },
      'parent_issue_id' => { 'type' => %w[integer null],
                             'description' => 'Id of a visible issue to make this a subtask of; null removes ' \
                                              'the parent. Requires the manage_subtasks permission.' },
      'is_private' => { 'type' => 'boolean',
                        'description' => 'Mark the issue private. Requires the set_issues_private ' \
                                         'permission (or set_own_issues_private on your own issues).' },
      'custom_fields' => CUSTOM_FIELDS_PROPERTY
    }.freeze

    # Argument name for each core attribute, for error messages.
    ARGUMENT_FOR = {
      'subject' => 'subject', 'description' => 'description', 'priority_id' => 'priority',
      'assigned_to_id' => 'assigned_to', 'start_date' => 'start_date', 'due_date' => 'due_date',
      'done_ratio' => 'done_ratio', 'estimated_hours' => 'estimated_hours', 'category_id' => 'category',
      'fixed_version_id' => 'fixed_version', 'parent_issue_id' => 'parent_issue_id', 'is_private' => 'is_private'
    }.freeze

    class << self
      # Permissions the fields in +arguments+ need on top of the tool's own.
      # Core's safe_attributes= sets a parent, or removes one, only with
      # manage_subtasks, and a token without that scope narrows it away, so the
      # HTTP gate must be able to challenge for it before the tool runs.
      def required_permissions(arguments)
        arguments.key?('parent_issue_id') ? %i[manage_subtasks] : []
      end

      # Applies every given argument in core's order: tracker, then status,
      # since the settable fields and the workflow depend on both, then the
      # other fields, then custom fields.
      def apply(issue, user, arguments)
        apply_tracker(issue, user, arguments['tracker'])
        apply_status(issue, user, arguments['status']) if arguments['status'].present?
        apply_attributes(issue, user, arguments)
        return if arguments['custom_fields'].blank?

        issue.safe_attributes = { 'custom_field_values' => IssueCustomFields.resolve(issue, user, arguments['custom_fields']) }
      end

      # Issue#attributes_editable? applies tracker-level role permissions but
      # not OAuth scopes, while allowed_to? applies scopes but not trackers, so
      # an edit needs both to agree.
      def editable?(issue, user)
        project = issue.project
        scoped = user.allowed_to?(:edit_issues, project) ||
                 (issue.author_id == user.id && user.allowed_to?(:edit_own_issues, project))
        scoped && issue.attributes_editable?(user)
      end

      # Issue#visible_custom_field_values hides fields the user's roles cannot see.
      def visible_custom_fields(issue, user)
        issue.visible_custom_field_values(user).map do |value|
          { id: value.custom_field_id, name: value.custom_field.name, value: value.value }
        end
      end

      def summary(issue, user)
        {
          id: issue.id,
          subject: issue.subject,
          description: issue.description,
          project_identifier: issue.project.identifier,
          tracker: issue.tracker&.name,
          status: issue.status&.name,
          priority: issue.priority&.name,
          author: Tools::Base.identity(issue.author),
          assigned_to: Tools::Base.identity(issue.assigned_to),
          start_date: issue.start_date&.iso8601,
          due_date: issue.due_date&.iso8601,
          done_ratio: issue.done_ratio,
          estimated_hours: issue.estimated_hours,
          category: issue.category&.name,
          fixed_version: issue.fixed_version&.name,
          parent_issue_id: issue.parent_id,
          is_private: issue.is_private?,
          created_on: issue.created_on&.iso8601,
          updated_on: issue.updated_on&.iso8601,
          custom_fields: visible_custom_fields(issue, user)
        }
      end

      private

      # Always runs, even without a tracker argument: on a new issue,
      # safe_attributes= picks the default tracker and initial status here.
      def apply_tracker(issue, user, name)
        attributes = {}
        if name.present?
          tracker = issue.allowed_target_trackers(user).find_by(name: name.to_s)
          raise ToolError, "Tracker #{name.inspect} is not available for this issue" if tracker.nil?

          attributes['tracker_id'] = tracker.id
        end
        issue.safe_attributes = attributes
      end

      # Core silently drops a status the workflow does not allow, so check it
      # here.
      def apply_status(issue, user, name)
        status = issue.new_statuses_allowed_to(user).detect { |s| s.name == name.to_s }
        if status.nil?
          raise ToolError, "Status #{name.inspect} is not an allowed transition for issue ##{issue.id}"
        end

        issue.safe_attributes = { 'status_id' => status.id }
      end

      def apply_attributes(issue, user, arguments)
        attributes = {}
        attributes['subject'] = arguments['subject'].to_s if arguments.key?('subject')
        attributes['description'] = arguments['description'].to_s if arguments.key?('description')
        attributes['priority_id'] = priority_id(arguments['priority']) if arguments['priority'].present?
        attributes['assigned_to_id'] = assignee_id(issue, arguments['assigned_to']) if arguments.key?('assigned_to')
        %w[start_date due_date].each do |field|
          attributes[field] = date(arguments[field], field) if arguments.key?(field)
        end
        attributes['done_ratio'] = arguments['done_ratio'].to_i if arguments.key?('done_ratio')
        attributes['estimated_hours'] = arguments['estimated_hours'] if arguments.key?('estimated_hours')
        attributes['category_id'] = category_id(issue, arguments['category']) if arguments.key?('category')
        if arguments.key?('fixed_version')
          attributes['fixed_version_id'] = version_id(issue, arguments['fixed_version'])
        end
        attributes['parent_issue_id'] = arguments['parent_issue_id'].to_s if arguments.key?('parent_issue_id')
        attributes['is_private'] = arguments['is_private'] ? '1' : '0' if arguments.key?('is_private')
        return if attributes.empty?

        refused = attributes.keys.reject { |name| issue.safe_attribute?(name, user) }
        if refused.any?
          raise ToolError, "You cannot set #{refused.map { |name| ARGUMENT_FOR.fetch(name, name) }.join(', ')} " \
                           'on this issue (permissions, workflow, or a value derived from subtasks)'
        end

        issue.safe_attributes = attributes
      end

      def priority_id(name)
        priority = IssuePriority.active.find_by(name: name.to_s)
        raise ToolError, "No active priority named #{name.inspect}" if priority.nil?

        priority.id
      end

      # Issue#assignable_users is what core's form offers: the project's
      # assignable members for the issue's tracker, groups when group
      # assignment is enabled, the author, and the current assignee.
      def assignee_id(issue, reference)
        return '' if reference.nil? || reference.to_s.strip.empty?

        candidates = issue.assignable_users
        assignee = if reference.is_a?(Integer)
                     candidates.detect { |principal| principal.id == reference }
                   else
                     name = reference.to_s
                     candidates.detect { |principal| principal.is_a?(User) && principal.login == name } ||
                       candidates.detect { |principal| principal.is_a?(Group) && principal.name == name }
                   end
        if assignee.nil?
          raise ToolError, "#{reference.inspect} is not an assignable user or group on #{issue.project.identifier}"
        end

        assignee.id
      end

      def date(value, field)
        return '' if value.nil?

        Date.iso8601(value.to_s).iso8601
      rescue ArgumentError
        raise ToolError, "#{field} must be a date in YYYY-MM-DD format"
      end

      def category_id(issue, reference)
        return '' if reference.nil?

        categories = issue.project.issue_categories
        category = reference.is_a?(Integer) ? categories.find_by(id: reference) : categories.find_by(name: reference.to_s)
        raise ToolError, "Project #{issue.project.identifier} has no issue category #{reference.inspect}" if category.nil?

        category.id
      end

      # assignable_versions is what core offers: open versions shared with the
      # issue's project, plus the issue's current version.
      def version_id(issue, reference)
        return '' if reference.nil?

        versions = issue.assignable_versions
        # Shared versions from other projects can repeat a name.
        matches = if reference.is_a?(Integer)
                    versions.select { |v| v.id == reference }
                  else
                    versions.select { |v| v.name == reference.to_s }
                  end
        raise ToolError, "No open version #{reference.inspect} is available for this issue" if matches.empty?
        if matches.size > 1
          raise ToolError, "Several versions are named #{reference.inspect}; pass the version id instead"
        end

        matches.first.id
      end
    end
  end
end
