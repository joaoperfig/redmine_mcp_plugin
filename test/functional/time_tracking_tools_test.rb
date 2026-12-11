# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers the time-tracking write surface added for ticket 77619: logging hours
# against an issue, discovering the activities a time entry can use, and
# discovering the required and custom fields that must be populated.
# Everything runs through a mounted MCP::Server so the public tool boundary is
# exercised, never the tool bodies directly.
class RedmineMcpPluginTimeTrackingToolsTest < ActiveSupport::TestCase
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :enumerations, :enabled_modules,
           :time_entries

  def setup
    Setting.plugin_redmine_mcp_plugin = RedmineMcpPlugin::Settings::DEFAULTS.merge('read_only' => '1')
    Setting.clear_cache
  end

  def teardown
    Setting.clear_cache
  end

  # --- discovery and annotations -------------------------------------------

  def test_log_time_is_hidden_in_read_only_mode
    names = tools_list(build_server(User.find(2))).map { |t| t[:name] }

    assert_not_includes names, 'log_time'
  end

  def test_log_time_is_listed_when_read_only_is_off
    with_read_only_off do
      names = tools_list(build_server(User.find(2))).map { |t| t[:name] }

      assert_includes names, 'log_time'
    end
  end

  def test_log_time_is_a_non_idempotent_non_destructive_write
    annotations = RedmineMcpPlugin::Tools::LogTime.to_h[:annotations]

    assert_not annotations[:readOnlyHint]
    assert_not annotations[:destructiveHint]
    assert_not annotations[:idempotentHint]
  end

  def test_list_time_entry_activities_is_a_read_tool
    annotations = RedmineMcpPlugin::Tools::ListTimeEntryActivities.to_h[:annotations]

    assert annotations[:readOnlyHint]
    assert_not annotations[:destructiveHint]
  end

  def test_list_time_entry_fields_is_a_read_tool
    annotations = RedmineMcpPlugin::Tools::ListTimeEntryFields.to_h[:annotations]

    assert annotations[:readOnlyHint]
    assert_not annotations[:destructiveHint]
  end

  def test_list_time_entries_is_a_read_tool
    annotations = RedmineMcpPlugin::Tools::ListTimeEntries.to_h[:annotations]

    assert annotations[:readOnlyHint]
    assert_not annotations[:destructiveHint]
  end

  # --- log_time -------------------------------------------------------------

  def test_log_time_logs_as_the_authenticated_user_with_project_defaults
    user = User.find(2)
    project = Project.find_by(identifier: 'ecookbook')

    with_read_only_off do
      result = call_as(user, 'log_time', 'issue_id' => 1, 'hours' => 1.5,
                       'comments' => 'MCP setup')[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      payload = result[:structuredContent]
      entry = TimeEntry.find(payload[:id])

      assert_equal user.id, entry.user_id, 'time is logged for the caller'
      assert_equal user.id, entry.author_id
      assert_equal 1, entry.issue_id
      assert_in_delta 1.5, entry.hours.to_f, 0.001
      assert_equal TimeEntryActivity.default_activity_id(user, project), entry.activity_id
      assert_equal user.today, entry.spent_on
      assert_equal 'MCP setup', entry.comments

      assert_equal entry.id, payload[:id]
      assert_equal user.id, payload[:user][:id]
      assert_equal 'ecookbook', payload[:project_identifier]
      assert_equal entry.activity_id, payload[:activity][:id]
    end
  end

  def test_log_time_logs_against_a_project_without_an_issue
    user = User.find(2)
    project = Project.find_by(identifier: 'ecookbook')

    with_read_only_off do
      result = call_as(user, 'log_time', 'project' => 'ecookbook', 'hours' => 1.5,
                       'comments' => 'Project-level work')[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      payload = result[:structuredContent]
      entry = TimeEntry.find(payload[:id])

      assert_equal user.id, entry.user_id, 'time is logged for the caller'
      assert_equal user.id, entry.author_id
      assert_equal project.id, entry.project_id
      assert_nil entry.issue_id
      assert_in_delta 1.5, entry.hours.to_f, 0.001
      assert_equal TimeEntryActivity.default_activity_id(user, project), entry.activity_id
      assert_equal user.today, entry.spent_on
      assert_equal 'Project-level work', entry.comments

      assert_equal entry.id, payload[:id]
      assert_nil payload[:issue_id]
      assert_equal 'ecookbook', payload[:project_identifier]
    end
  end

  def test_log_time_resolves_a_project_by_numeric_id
    user = User.find(2)
    project = Project.find_by(identifier: 'ecookbook')

    with_read_only_off do
      result = call_as(user, 'log_time', 'project' => project.id, 'hours' => 1)[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      entry = TimeEntry.find(result[:structuredContent][:id])
      assert_equal project.id, entry.project_id
      assert_nil entry.issue_id
    end
  end

  def test_log_time_requires_project_or_issue_id
    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/Provide project or issue_id/, result[:content].first[:text])
    end
  end

  def test_log_time_rejects_an_issue_that_is_not_in_the_given_project
    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'project' => 'onlinestore',
                       'issue_id' => 1, 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/is not in project/, result[:content].first[:text])
    end
  end

  def test_log_time_reports_an_invisible_project_as_not_found
    with_read_only_off do
      result = call_as(User.find(3), 'log_time', 'project' => 'private-child', 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/No visible project/, result[:content].first[:text])
    end
  end

  def test_log_time_refuses_a_project_without_time_tracking
    with_read_only_off do
      result = call_as(User.find(1), 'log_time', 'project' => 'onlinestore', 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/time tracking module is not enabled/, result[:content].first[:text])
    end
  end

  def test_log_time_honors_per_project_authorize_for_a_project_context
    Role.find(4).remove_permission!(:log_time)

    with_read_only_off do
      result = call_as(User.find(3), 'log_time', 'project' => 'subproject1', 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/permission/i, result[:content].first[:text])
    end
  end

  def test_log_time_requires_issue_id_when_redmine_requires_it
    with_settings(:timelog_required_fields => ['issue_id']) do
      with_read_only_off do
        result = call_as(User.find(2), 'log_time', 'project' => 'ecookbook', 'hours' => 1)[:result]

        assert result[:isError]
        assert_match(/Issue cannot be blank/i, result[:content].first[:text])
      end
    end
  end

  def test_log_time_resolves_activity_by_name_and_by_numeric_id
    with_read_only_off do
      by_name = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                        'activity_id' => 'QA')[:result]
      assert_not by_name[:isError], by_name[:content]&.first&.dig(:text)
      assert_equal 11, TimeEntry.find(by_name[:structuredContent][:id]).activity_id

      by_id = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                      'activity_id' => 9)[:result]
      assert_not by_id[:isError], by_id[:content]&.first&.dig(:text)
      assert_equal 9, TimeEntry.find(by_id[:structuredContent][:id]).activity_id
    end
  end

  # With no default activity marked, the project still has active activities,
  # so the refusal must ask for activity_id rather than claim there are none.
  def test_log_time_without_a_default_activity_asks_for_activity_id
    TimeEntryActivity.update_all(is_default: false)
    Role.update_all(default_time_entry_activity_id: nil)

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1)[:result]

      assert result[:isError]
      text = result[:content].first[:text]
      assert_match(/no default time entry activity/, text)
      assert_match(/activity_id/, text)
      assert_match(/list_time_entry_activities/, text)
      assert_includes text, 'Design'
    end
  end

  def test_log_time_honors_an_explicit_spent_on_date
    spent_on = Date.yesterday

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'spent_on' => spent_on.iso8601)[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      assert_equal spent_on, TimeEntry.find(result[:structuredContent][:id]).spent_on
    end
  end

  def test_log_time_rejects_an_invalid_spent_on_date
    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'spent_on' => '2026-02-30')[:result]

      assert result[:isError]
      assert_match(/YYYY-MM-DD/, result[:content].first[:text])
    end
  end

  def test_log_time_rejects_an_activity_not_available_on_the_project
    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'activity_id' => 14)[:result]

      assert result[:isError]
      assert_match(/No active time entry activity/, result[:content].first[:text])
    end
  end

  def test_log_time_reports_an_invisible_issue_as_not_found
    with_read_only_off do
      # Issue 6 belongs to the private project 5, which dlopper (3) cannot see.
      result = call_as(User.find(3), 'log_time', 'issue_id' => 6, 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/No visible issue/, result[:content].first[:text])
    end
  end

  # dlopper (3) has log_time through the Developer role on project 1, so the tool
  # stays discoverable. On the public project 3 they are only a non-member;
  # stripping log_time from the Non member role leaves the per-project
  # authorize! refusal as the gate that trips.
  def test_log_time_honors_per_project_authorize
    Role.find(4).remove_permission!(:log_time)

    with_read_only_off do
      result = call_as(User.find(3), 'log_time', 'issue_id' => 5, 'hours' => 1)[:result]

      assert result[:isError]
      assert_match(/permission/i, result[:content].first[:text])
    end
  end

  def test_log_time_saves_custom_fields_by_id_and_name
    phase = TimeEntryCustomField.create!(name: 'MCP Phase', field_format: 'list',
                                         possible_values: %w[Build Review])
    ticket = TimeEntryCustomField.create!(name: 'MCP Ticket', field_format: 'string')

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => [{ 'id' => phase.id, 'value' => 'Build' },
                                           { 'name' => 'MCP Ticket', 'value' => 'ABC-1' }])[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      entry = TimeEntry.find(result[:structuredContent][:id])

      assert_equal 'Build', entry.custom_field_value(phase)
      assert_equal 'ABC-1', entry.custom_field_value(ticket)
    end
  end

  def test_log_time_needs_exactly_one_of_id_or_name_per_custom_field
    ticket = TimeEntryCustomField.create!(name: 'MCP Ticket', field_format: 'string')

    with_read_only_off do
      [{ 'value' => 'x' }, { 'id' => ticket.id, 'name' => 'MCP Ticket', 'value' => 'x' }].each do |item|
        result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                         'custom_fields' => [item])[:result]

        assert result[:isError]
        assert_match(/exactly one of id or name/, result[:content].first[:text])
      end
    end
  end

  def test_log_time_refuses_a_custom_field_given_twice
    ticket = TimeEntryCustomField.create!(name: 'MCP Ticket', field_format: 'string')

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => [{ 'id' => ticket.id, 'value' => 'a' },
                                           { 'name' => 'MCP Ticket', 'value' => 'b' }])[:result]

      assert result[:isError]
      assert_match(/given more than once/, result[:content].first[:text])
    end
  end

  def test_log_time_still_accepts_custom_fields_as_an_object
    phase = TimeEntryCustomField.create!(name: 'MCP Phase', field_format: 'list',
                                         possible_values: %w[Build Review])
    ticket = TimeEntryCustomField.create!(name: 'MCP Ticket', field_format: 'string')

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => { phase.id.to_s => 'Build', 'MCP Ticket' => 'ABC-1' })[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      entry = TimeEntry.find(result[:structuredContent][:id])

      assert_equal 'Build', entry.custom_field_value(phase)
      assert_equal 'ABC-1', entry.custom_field_value(ticket)

      payload_fields = result[:structuredContent][:custom_fields].index_by { |field| field[:name] }
      assert_equal 'Build', payload_fields['MCP Phase'][:value]
      assert_equal 'ABC-1', payload_fields['MCP Ticket'][:value]
    end
  end

  def test_log_time_normalizes_boolean_custom_field_values
    overtime = TimeEntryCustomField.create!(name: 'MCP Overtime', field_format: 'bool')

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => [{ 'id' => overtime.id, 'value' => true }])[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      entry = TimeEntry.find(result[:structuredContent][:id])

      assert_equal '1', entry.custom_field_value(overtime)
    end
  end

  def test_log_time_rejects_an_invalid_boolean_custom_field
    overtime = TimeEntryCustomField.create!(name: 'MCP Overtime', field_format: 'bool')

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => [{ 'id' => overtime.id, 'value' => 'maybe' }])[:result]

      assert result[:isError]
      assert_match(/expects a boolean value/, result[:content].first[:text])
    end
  end

  def test_log_time_requires_required_custom_field
    required = TimeEntryCustomField.create!(name: 'MCP Required', field_format: 'string',
                                            is_required: true)

    with_read_only_off do
      missing = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1)[:result]
      assert missing[:isError]
      assert_match(/Mcp required cannot be blank/i, missing[:content].first[:text])

      supplied = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                         'custom_fields' => [{ 'id' => required.id, 'value' => 'present' }])[:result]
      assert_not supplied[:isError], supplied[:content]&.first&.dig(:text)
    end
  end

  def test_log_time_requires_comments_when_configured
    with_settings(:timelog_required_fields => ['comments']) do
      with_read_only_off do
        missing = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1)[:result]
        assert missing[:isError]
        assert_match(/Comment cannot be blank/i, missing[:content].first[:text])

        supplied = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                           'comments' => 'required note')[:result]
        assert_not supplied[:isError], supplied[:content]&.first&.dig(:text)
      end
    end
  end

  def test_log_time_rejects_an_unavailable_custom_field
    hidden = TimeEntryCustomField.create!(name: 'MCP Hidden', field_format: 'string',
                                          visible: false, role_ids: [1])

    with_read_only_off do
      [{ 'id' => hidden.id }, { 'name' => 'No such field' }].each do |reference|
        result = call_as(User.find(3), 'log_time', 'issue_id' => 1, 'hours' => 1,
                         'custom_fields' => [reference.merge('value' => 'value')])[:result]

        assert result[:isError]
        assert_match(/Unknown or non-editable time entry custom field/,
                     result[:content].first[:text])
      end
    end
  end

  def test_log_time_accepts_multiple_values_for_a_multiple_custom_field
    tags = TimeEntryCustomField.create!(name: 'MCP Tags', field_format: 'list',
                                        possible_values: %w[one two three], multiple: true)

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => [{ 'id' => tags.id, 'value' => %w[one three] }])[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      entry = TimeEntry.find(result[:structuredContent][:id])

      assert_equal %w[one three], entry.custom_field_value(tags).sort
    end
  end

  def test_log_time_rejects_an_array_for_a_single_custom_field
    field = TimeEntryCustomField.create!(name: 'MCP Single', field_format: 'string')

    with_read_only_off do
      result = call_as(User.find(2), 'log_time', 'issue_id' => 1, 'hours' => 1,
                       'custom_fields' => [{ 'id' => field.id, 'value' => %w[one two] }])[:result]

      assert result[:isError]
      assert_match(/accepts a single value/, result[:content].first[:text])
    end
  end

  # --- list_time_entry_fields -----------------------------------------------

  def test_list_time_entry_fields_lists_required_and_possible_values
    phase = TimeEntryCustomField.create!(name: 'MCP Phase', description: 'Delivery phase',
                                         field_format: 'list', possible_values: %w[Build Review],
                                         is_required: true)
    overtime = TimeEntryCustomField.create!(name: 'MCP Overtime', field_format: 'bool',
                                            default_value: '0')

    with_settings(:timelog_required_fields => ['comments']) do
      result = call_as(User.find(2), 'list_time_entry_fields', 'issue_id' => 1)[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      payload = result[:structuredContent]

      assert_equal 'ecookbook', payload[:project_identifier]
      assert_equal 1, payload[:issue_id]
      assert_includes payload[:required_fields], 'issue_id'
      assert_includes payload[:required_fields], 'hours'
      assert_includes payload[:required_fields], 'comments'

      fields = payload[:custom_fields].index_by { |field| field[:name] }
      assert_equal 'list', fields['MCP Phase'][:field_format]
      assert fields['MCP Phase'][:is_required]
      assert_equal [{ label: 'Build', value: 'Build' }, { label: 'Review', value: 'Review' }],
                   fields['MCP Phase'][:possible_values]

      assert_equal 'bool', fields['MCP Overtime'][:field_format]
      assert_equal %w[1 0], fields['MCP Overtime'][:possible_values].map { |value| value[:value] }
      assert_equal '0', fields['MCP Overtime'][:default_value]

      assert_equal [{ id: phase.id, name: 'MCP Phase', field_format: 'list' }],
                   payload[:required_custom_fields]
      assert_equal overtime.id, fields['MCP Overtime'][:id]
    end
  end

  def test_list_time_entry_fields_resolves_a_project_without_an_issue
    TimeEntryCustomField.create!(name: 'MCP Project Field', field_format: 'string')

    result = call_as(User.find(2), 'list_time_entry_fields', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]
    assert_equal 'ecookbook', payload[:project_identifier]
    assert_nil payload[:issue_id]
    assert_includes payload[:required_fields], 'hours'
    assert_not_includes payload[:required_fields], 'issue_id'
    assert_includes payload[:custom_fields].map { |field| field[:name] }, 'MCP Project Field'
  end

  # Runs on every supported Redmine: 6.1 has no default_value_mode column, so
  # a fixed date default must not depend on it.
  def test_list_time_entry_fields_reports_a_fixed_date_default
    TimeEntryCustomField.create!(name: 'MCP Due', field_format: 'date', default_value: '2026-01-15')

    result = call_as(User.find(2), 'list_time_entry_fields', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    field = result[:structuredContent][:custom_fields].find { |f| f[:name] == 'MCP Due' }
    assert_equal '2026-01-15', field[:default_value]
  end

  def test_list_time_entry_fields_requires_issue_id_when_redmine_requires_it
    with_settings(:timelog_required_fields => ['issue_id']) do
      result = call_as(User.find(2), 'list_time_entry_fields', 'project' => 'ecookbook')[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      assert_includes result[:structuredContent][:required_fields], 'issue_id'
    end
  end

  def test_list_time_entry_fields_includes_project_required_fields
    with_settings(:timelog_required_fields => ['comments']) do
      result = call_as(User.find(2), 'list_time_entry_fields', 'project' => 'ecookbook')[:result]

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      required = result[:structuredContent][:required_fields]

      assert_includes required, 'hours'
      assert_includes required, 'comments'
      assert_not_includes required, 'issue_id'
    end
  end

  def test_list_time_entry_fields_includes_project_required_custom_fields
    required = TimeEntryCustomField.create!(name: 'MCP Project Required', field_format: 'string',
                                            is_required: true)

    result = call_as(User.find(2), 'list_time_entry_fields', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    refs = result[:structuredContent][:required_custom_fields]
    assert_includes refs.map { |field| field[:name] }, required.name
  end

  def test_list_time_entry_fields_filters_role_scoped_fields
    TimeEntryCustomField.create!(name: 'MCP Manager', field_format: 'string',
                                 visible: false, role_ids: [1])
    TimeEntryCustomField.create!(name: 'MCP Developer', field_format: 'string',
                                 visible: false, role_ids: [2])

    result = call_as(User.find(3), 'list_time_entry_fields', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    names = result[:structuredContent][:custom_fields].map { |field| field[:name] }
    assert_includes names, 'MCP Developer'
    assert_not_includes names, 'MCP Manager'
  end

  def test_list_time_entry_fields_requires_project_or_issue
    result = call_as(User.find(2), 'list_time_entry_fields')[:result]

    assert result[:isError]
    assert_match(/Provide project or issue_id/, result[:content].first[:text])
  end

  def test_list_time_entry_fields_refuses_an_invisible_project
    result = call_as(User.find(3), 'list_time_entry_fields', 'project' => 'private-child')[:result]

    assert result[:isError]
    assert_match(/No visible project/, result[:content].first[:text])
  end

  def test_list_time_entry_fields_refuses_a_project_without_time_tracking
    result = call_as(User.find(1), 'list_time_entry_fields', 'project' => 'onlinestore')[:result]

    assert result[:isError]
    assert_match(/time tracking module is not enabled/, result[:content].first[:text])
  end

  # --- list_time_entries ----------------------------------------------------

  def test_list_time_entries_lists_a_projects_entries
    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 3, payload[:total_count]
    assert_equal 3, payload[:returned]
    assert_in_delta 155.25, payload[:total_hours], 0.001
    assert_equal [3, 1, 2], payload[:time_entries].map { |entry| entry[:id] },
                 'newest spent_on first, then id descending'

    first = payload[:time_entries].first
    assert_equal({ id: 1, identifier: 'ecookbook', name: 'eCookbook' }, first[:project])
    assert_equal({ id: 3, subject: 'Error 281 when updating a recipe' }, first[:issue])
    assert_equal 1, first[:user][:id]
    assert_equal 'Design', first[:activity][:name]
  end

  def test_list_time_entries_returns_visible_custom_fields
    field = TimeEntryCustomField.create!(name: 'MCP Ticket', field_format: 'string')
    CustomValue.create!(customized: TimeEntry.find(1), custom_field: field, value: 'ABC-1')

    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    entry = result[:structuredContent][:time_entries].find { |row| row[:id] == 1 }
    assert_includes entry[:custom_fields], { id: field.id, name: 'MCP Ticket', value: 'ABC-1' }
  end

  def test_list_time_entries_includes_subprojects_by_default
    result = call_as(User.find(3), 'list_time_entries', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 4, payload[:total_count]
    assert_in_delta 162.9, payload[:total_hours], 0.001
    assert_equal [4, 3, 1, 2], payload[:time_entries].map { |entry| entry[:id] }

    subproject_entry = payload[:time_entries].find { |entry| entry[:id] == 4 }
    assert_equal 'subproject1', subproject_entry[:project][:identifier]
    assert_nil subproject_entry[:issue]
  end

  def test_list_time_entries_can_exclude_subprojects
    result = call_as(User.find(3), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 3, payload[:total_count]
    assert_in_delta 155.25, payload[:total_hours], 0.001
    assert_equal [3, 1, 2], payload[:time_entries].map { |entry| entry[:id] }
  end

  def test_list_time_entries_resolves_a_project_by_numeric_id
    result = call_as(User.find(2), 'list_time_entries', 'project' => 1,
                     'include_subprojects' => false, 'limit' => 1)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 3, result[:structuredContent][:total_count]
    assert_equal 1, result[:structuredContent][:returned]
  end

  def test_list_time_entries_includes_project_level_entries
    result = call_as(User.find(1), 'list_time_entries', 'project' => 'subproject1')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]
    row = payload[:time_entries].find { |entry| entry[:id] == 4 }

    assert_not_nil row
    assert_nil row[:issue]
    assert_equal 'subproject1', row[:project][:identifier]
    assert_equal 7.65, row[:hours]
    assert_in_delta 7.65, payload[:total_hours], 0.001
  end

  def test_list_time_entries_filters_by_issue
    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'issue_id' => 1)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal [1, 2], payload[:time_entries].map { |entry| entry[:id] }.sort
    assert_in_delta 154.25, payload[:total_hours], 0.001
  end

  def test_list_time_entries_lists_an_issues_entries_without_a_project
    result = call_as(User.find(2), 'list_time_entries', 'issue_id' => 1)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 2, payload[:total_count]
    assert_equal [1, 2], payload[:time_entries].map { |entry| entry[:id] }.sort
    assert_equal 'ecookbook', payload[:time_entries].first[:project][:identifier]
    assert_equal 1, payload[:time_entries].first[:issue][:id]
    assert_in_delta 154.25, payload[:total_hours], 0.001
  end

  def test_list_time_entries_lists_all_visible_entries_without_context
    result = call_as(User.find(3), 'list_time_entries')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 4, payload[:total_count]
    assert_equal [4, 3, 1, 2], payload[:time_entries].map { |entry| entry[:id] }
    assert_in_delta 162.9, payload[:total_hours], 0.001
  end

  def test_list_time_entries_global_scope_excludes_projects_without_time_tracking
    result = call_as(User.find(1), 'list_time_entries')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    ids = result[:structuredContent][:time_entries].map { |entry| entry[:id] }

    assert_equal [4, 3, 1, 2], ids
    assert_not_includes ids, 5, 'time entries in a project without time tracking stay hidden'
  end

  def test_list_time_entries_filters_global_results_by_user_and_date
    result = call_as(User.find(3), 'list_time_entries', 'user_id' => 1,
                     'spent_on_from' => '2007-04-01',
                     'spent_on_to' => '2007-04-30')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 2, payload[:total_count]
    assert_equal [4, 3], payload[:time_entries].map { |entry| entry[:id] }
    assert_in_delta 8.65, payload[:total_hours], 0.001
  end

  def test_list_time_entries_filters_by_user
    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false, 'user_id' => 1)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal [2, 3], payload[:time_entries].map { |entry| entry[:id] }.sort
    assert_in_delta 151.0, payload[:total_hours], 0.001
  end

  def test_list_time_entries_filters_by_activity
    result = call_as(User.find(3), 'list_time_entries', 'project' => 'ecookbook',
                     'activity_id' => 10)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 1, payload[:total_count]
    assert_equal [4], payload[:time_entries].map { |entry| entry[:id] }
    assert_in_delta 7.65, payload[:total_hours], 0.001
  end

  def test_list_time_entries_filters_by_spent_on_range
    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false,
                     'spent_on_from' => '2007-03-01', 'spent_on_to' => '2007-03-31')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal [1, 2], payload[:time_entries].map { |entry| entry[:id] }.sort
    assert_in_delta 154.25, payload[:total_hours], 0.001
  end

  def test_list_time_entries_rejects_an_invalid_spent_on_date
    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'spent_on_from' => '2026-02-30')[:result]

    assert result[:isError]
    assert_match(/ISO-8601 date/, result[:content].first[:text])
  end

  def test_list_time_entries_paginates
    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false, 'limit' => 1, 'offset' => 1)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal 3, payload[:total_count]
    assert_equal 1, payload[:returned]
    assert_equal 1, payload[:offset]
    assert payload[:has_more]
    assert_in_delta 155.25, payload[:total_hours], 0.001
    assert_equal [1], payload[:time_entries].map { |entry| entry[:id] }
  end

  def test_list_time_entries_rejects_an_issue_outside_the_project_tree
    result = call_as(User.find(1), 'list_time_entries', 'project' => 'ecookbook',
                     'issue_id' => 4)[:result]

    assert result[:isError]
    assert_match(/is not in project/, result[:content].first[:text])
  end

  def test_list_time_entries_accepts_an_issue_in_a_subproject
    entry = TimeEntry.create!(project: Project.find(3), issue: Issue.find(5),
                              user: User.find(1), author: User.find(1),
                              activity: TimeEntryActivity.find(10), hours: 2.5,
                              spent_on: Date.new(2026, 1, 2))

    result = call_as(User.find(1), 'list_time_entries', 'project' => 'ecookbook',
                     'issue_id' => 5)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]
    assert_equal [entry.id], payload[:time_entries].map { |row| row[:id] }
    assert_in_delta 2.5, payload[:total_hours], 0.001

    rejected = call_as(User.find(1), 'list_time_entries', 'project' => 'ecookbook',
                       'issue_id' => 5, 'include_subprojects' => false)[:result]
    assert rejected[:isError]
    assert_match(/is not in project/, rejected[:content].first[:text])
  end

  def test_list_time_entries_refuses_an_invisible_project
    result = call_as(User.find(3), 'list_time_entries', 'project' => 'private-child')[:result]

    assert result[:isError]
    assert_match(/No visible project/, result[:content].first[:text])
  end

  def test_list_time_entries_refuses_an_invisible_issue_without_a_project
    result = call_as(User.find(3), 'list_time_entries', 'issue_id' => 6)[:result]

    assert result[:isError]
    assert_match(/No visible issue/, result[:content].first[:text])
  end

  def test_list_time_entries_refuses_a_project_without_time_tracking
    result = call_as(User.find(1), 'list_time_entries', 'project' => 'onlinestore')[:result]

    assert result[:isError]
    assert_match(/time tracking module is not enabled/, result[:content].first[:text])
  end

  def test_list_time_entries_refuses_an_issue_without_time_tracking
    result = call_as(User.find(1), 'list_time_entries', 'issue_id' => 4)[:result]

    assert result[:isError]
    assert_match(/time tracking module is not enabled/, result[:content].first[:text])
  end

  def test_list_time_entries_honors_role_time_entry_visibility
    Role.find(1).update!(time_entries_visibility: 'own')

    result = call_as(User.find(2), 'list_time_entries', 'project' => 'ecookbook',
                     'include_subprojects' => false)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal [1], payload[:time_entries].map { |entry| entry[:id] }
    assert_in_delta 4.25, payload[:total_hours], 0.001
  end

  def test_list_time_entries_honors_role_time_entry_visibility_for_an_issue
    Role.find(1).update!(time_entries_visibility: 'own')

    result = call_as(User.find(2), 'list_time_entries', 'issue_id' => 1)[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    assert_equal [1], payload[:time_entries].map { |entry| entry[:id] }
    assert_in_delta 4.25, payload[:total_hours], 0.001
  end

  def test_list_time_entries_global_scope_respects_role_time_entry_visibility
    Role.find(1).update!(time_entries_visibility: 'own')

    result = call_as(User.find(2), 'list_time_entries')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]

    # Manager/own limits project 1 to jsmith's entry. The public subproject is
    # governed by the Non member/all role, so its entry remains visible.
    assert_equal [4, 1], payload[:time_entries].map { |entry| entry[:id] }
    assert_in_delta 11.9, payload[:total_hours], 0.001
  end

  # dlopper (3) has view_time_entries through the Developer role on project 1,
  # so the tool stays discoverable. On the public project 3 they are only a
  # non-member; stripping the permission from the Non member role leaves the
  # per-project authorize! refusal as the gate that trips.
  def test_list_time_entries_honors_per_project_authorize
    Role.find(4).remove_permission!(:view_time_entries)

    result = call_as(User.find(3), 'list_time_entries', 'project' => 'subproject1')[:result]

    assert result[:isError]
    assert_match(/permission/i, result[:content].first[:text])
  end

  def test_list_time_entries_honors_per_project_authorize_for_an_issue
    Role.find(4).remove_permission!(:view_time_entries)

    result = call_as(User.find(3), 'list_time_entries', 'issue_id' => 5)[:result]

    assert result[:isError]
    assert_match(/permission/i, result[:content].first[:text])
  end

  def test_list_time_entries_omits_an_issue_the_caller_cannot_see
    project = Project.find_by(identifier: 'subproject1')
    entry = TimeEntry.create!(project: project, issue: Issue.find(14),
                              user: User.find(1), author: User.find(1),
                              activity: TimeEntryActivity.find(10), hours: 1,
                              spent_on: Date.new(2026, 1, 1))

    result = call_as(User.find(3), 'list_time_entries', 'project' => 'subproject1')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    row = result[:structuredContent][:time_entries].find { |candidate| candidate[:id] == entry.id }

    assert_not_nil row
    assert_nil row[:issue], 'private issue details must not leak'
  end

  # --- list_time_entry_activities ------------------------------------------

  def test_list_time_entry_activities_lists_shared_activities_by_default
    result = call_as(User.find(2), 'list_time_entry_activities')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]
    names = payload[:activities].map { |activity| activity[:name] }

    assert_nil payload[:project_identifier]
    assert_includes names, 'Design'
    assert_includes names, 'Development'
    assert_includes names, 'QA'
    assert_not_includes names, 'Inactive Activity'
    assert_equal ['Development'], payload[:activities].select { |a| a[:is_default] }.map { |a| a[:name] }
  end

  def test_list_time_entry_activities_includes_a_projects_own_activities
    project = Project.find_by(identifier: 'ecookbook')
    project.time_entry_activities.create!(name: 'MCP Review', active: true)

    result = call_as(User.find(2), 'list_time_entry_activities', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    payload = result[:structuredContent]
    names = payload[:activities].map { |activity| activity[:name] }

    assert_equal 'ecookbook', payload[:project_identifier]
    assert_includes names, 'MCP Review'
    assert_includes names, 'Development'
  end

  def test_list_time_entry_activities_refuses_an_invisible_project
    result = call_as(User.find(3), 'list_time_entry_activities', 'project' => 'private-child')[:result]

    assert result[:isError]
    assert_match(/No visible project/, result[:content].first[:text])
  end

  def test_list_time_entry_activities_refuses_a_project_without_time_tracking
    result = call_as(User.find(1), 'list_time_entry_activities', 'project' => 'onlinestore')[:result]

    assert result[:isError]
    assert_match(/time tracking module is not enabled/, result[:content].first[:text])
  end

  private

  def build_server(user)
    RedmineMcpPlugin::McpServer.build(
      tools: RedmineMcpPlugin::Registry.all.select { |tool| tool.available_to?(user, oauth_scopes: nil) },
      server_context: { user: user, auth: { mode: :api_key } }
    )
  end

  def call_as(user, name, arguments = {})
    build_server(user).handle(
      { jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: name, arguments: arguments } }
    )
  end

  def tools_list(server)
    server.handle({ jsonrpc: '2.0', id: 1, method: 'tools/list', params: {} })[:result][:tools]
  end

  def with_read_only_off
    Setting.plugin_redmine_mcp_plugin = RedmineMcpPlugin::Settings::DEFAULTS.merge('read_only' => '0')
    Setting.clear_cache
    yield
  ensure
    Setting.plugin_redmine_mcp_plugin = RedmineMcpPlugin::Settings::DEFAULTS.merge('read_only' => '1')
    Setting.clear_cache
  end
end
