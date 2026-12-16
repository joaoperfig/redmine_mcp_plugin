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
                         'description' => 'Who to assign the issue to: a user or group id, a user login, a ' \
                                          'user display name, or a group name. Groups need group assignment ' \
                                          'enabled in Redmine. An empty string or null unassigns. Use ' \
                                          'list_assignable_principals to discover valid assignees.' },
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

      # Resolves a user or group reference to a principal id, returning '' for
      # unassignment and nil when nothing matches. +candidates+ is the authority
      # set: Issue#assignable_users for assignment, Principal.visible for
      # read-side filtering. Ambiguous display-name matches are refused rather
      # than guessed, since picking one silently could assign work to the wrong
      # person or group.
      def principal_id(reference, candidates)
        return '' if reference.nil? || reference.to_s.strip.empty?

        matches = matching_principals(reference, candidates)
        return matches.first.id if matches.size == 1
        return nil if matches.empty?

        details = matches.map { |principal| describe_principal(principal) }.join('; ')
        raise ToolError, "#{reference.inspect} matches several principals; pass the id instead: #{details}"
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
        id = principal_id(reference, issue.assignable_users)
        return id unless id.nil?

        if group_assignment_disabled?(issue, reference)
          raise ToolError,
                "Group assignment is disabled in Redmine; enable it to assign #{reference.inspect} " \
                "on #{issue.project.identifier}"
        end

        raise ToolError, "#{reference.inspect} is not an assignable user or group on #{issue.project.identifier}"
      end

      # Collects every candidate matching an id, user login, or displayed name
      # (a group's name is its displayed name). Matching is case-insensitive and
      # ignores surrounding whitespace. A numeric string is tried as an id only
      # when no login or name matched, so a login such as "1234" still works.
      def matching_principals(reference, candidates)
        candidates = candidates.to_a
        return candidates.select { |principal| principal.id == reference } if reference.is_a?(Integer)

        raw = reference.to_s.strip
        matches = candidates.select do |principal|
          (principal.is_a?(User) && principal.login.to_s.casecmp?(raw)) ||
            principal.name.to_s.casecmp?(raw)
        end
        return matches if matches.any? || !raw.match?(/\A\d+\z/)

        candidates.select { |principal| principal.id == raw.to_i }
      end

      def describe_principal(principal)
        description = "#{principal.name} (#{principal.is_a?(Group) ? 'Group' : 'User'}, id #{principal.id}"
        description += ", login #{principal.login}" if principal.is_a?(User)
        "#{description})"
      end

      # Group assignment is a site-wide setting, not a per-project one. Only
      # name the cause when the reference really resolves to a project member
      # group, so an ordinary typo keeps the generic not-assignable message.
      def group_assignment_disabled?(issue, reference)
        return false if Setting.issue_group_assignment?

        # Project#members is users only, so read the raw memberships to see
        # group principals too.
        groups = issue.project.memberships.filter_map do |member|
          principal = member.principal
          principal if principal.is_a?(Group)
        end
        matching_principals(reference, groups).any?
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
