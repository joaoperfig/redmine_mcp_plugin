# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers editing an existing issue through the mounted MCP server: standard
# fields, custom fields, ownership visibility, and per-project edit_issues.
class RedmineMcpPluginUpdateIssueTest < ActiveSupport::TestCase
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :enumerations, :enabled_modules,
           :journals, :journal_details, :custom_fields, :custom_fields_projects,
           :custom_fields_trackers, :custom_values, :workflows, :versions, :issue_categories,
           :projects_trackers

  def setup
    Setting.plugin_redmine_mcp_plugin = RedmineMcpPlugin::Settings::DEFAULTS.merge('read_only' => '0')
    Setting.clear_cache
    @user = User.find(2)
    Role.find(1).add_permission!(:edit_issues)
  end

  def teardown
    Setting.clear_cache
    User.current = nil
  end

  def test_updates_standard_fields_and_records_a_journal
    issue = Issue.find(1)
    journals_before = Journal.where(journalized: issue).count

    result = update_issue_as(@user, issue,
                             'subject' => 'MCP updated', 'description' => 'Updated body',
                             'priority' => 'High', 'assigned_to' => 'jsmith')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue.reload
    assert_equal 'MCP updated', issue.subject
    assert_equal 'Updated body', issue.description
    assert_equal 'High', issue.priority.name
    assert_equal 'jsmith', issue.assigned_to.login
    assert_equal journals_before + 1, Journal.where(journalized: issue).count
    assert_equal result[:structuredContent][:journal_id], issue.journals.order(:id).last.id
  end

  def test_updates_the_description_on_its_own
    issue = Issue.find(1)

    result = update_issue_as(@user, issue, 'description' => 'Replacement body')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue.reload
    assert_equal 'Replacement body', issue.description
    assert_equal 'Replacement body', result[:structuredContent][:description]
    detail = issue.journals.order(:id).last.details.find { |d| d.prop_key == 'description' }
    assert_equal 'Replacement body', detail.value
  end

  def test_clears_the_description
    issue = Issue.find(1)

    result = update_issue_as(@user, issue, 'description' => '')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue.reload
    assert_equal '', issue.description
    assert_equal '', result[:structuredContent][:description]
  end

  def test_moves_an_issue_to_an_available_tracker
    issue = Issue.find(1)

    result = update_issue_as(@user, issue, 'tracker' => 'Feature request')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 'Feature request', issue.reload.tracker.name
    assert_equal 'Feature request', result[:structuredContent][:tracker]
  end

  def test_changes_the_status_through_the_workflow
    issue = Issue.find(1)

    result = update_issue_as(@user, issue, 'status' => 'Assigned')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 'Assigned', issue.reload.status.name
    assert_equal 'Assigned', result[:structuredContent][:status]
  end

  def test_refuses_a_status_the_workflow_does_not_allow
    issue = Issue.find(1)
    WorkflowTransition.where(role_id: 1, tracker_id: issue.tracker_id, old_status_id: issue.status_id,
                             new_status_id: 2).delete_all

    result = update_issue_as(@user, issue, 'status' => 'Assigned')

    assert result[:isError]
    assert_match(/not an allowed transition/, result[:content].first[:text])
    assert_equal 'New', issue.reload.status.name
  end

  def test_unassigns_with_an_empty_assigned_to
    issue = Issue.find(1)
    issue.update_column(:assigned_to_id, 3)

    result = update_issue_as(@user, issue, 'assigned_to' => '')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_nil issue.reload.assigned_to
    assert_nil result[:structuredContent][:assigned_to]
  end

  def test_unassigns_with_a_null_assigned_to
    issue = Issue.find(1)
    issue.update_column(:assigned_to_id, 3)

    result = update_issue_as(@user, issue, 'assigned_to' => nil)

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_nil issue.reload.assigned_to
  end

  def test_resolves_custom_fields_against_the_new_tracker
    field = IssueCustomField.create!(name: 'Feature flag', field_format: 'string', is_for_all: true,
                                     tracker_ids: [2])

    result = update_issue_as(@user, Issue.find(1),
                             'tracker' => 'Feature request',
                             'custom_fields' => [{ 'name' => 'Feature flag', 'value' => 'yes' }])

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue = Issue.find(1)
    assert_equal 'Feature request', issue.tracker.name
    assert_equal 'yes', issue.custom_field_value(field)
  end

  def test_updates_a_custom_field_by_name
    result = update_issue_as(@user, Issue.find(1),
                             'custom_fields' => [{ 'name' => 'Database', 'value' => 'PostgreSQL' }])

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue = Issue.find(1)
    assert_equal 'PostgreSQL', issue.custom_field_value(CustomField.find(1))
    database = result[:structuredContent][:custom_fields].find { |f| f[:id] == 1 }
    assert_equal 'PostgreSQL', database[:value]
  end

  def test_updates_a_custom_field_by_id
    result = update_issue_as(@user, Issue.find(1),
                             'custom_fields' => [{ 'id' => 1, 'value' => 'Oracle' }])

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 'Oracle', Issue.find(1).custom_field_value(CustomField.find(1))
  end

  def test_maps_an_enumeration_label_to_its_stored_id
    field = enumeration_issue_field
    maintenance = field.enumerations.find_by(name: 'Maintenance')

    result = update_issue_as(@user, Issue.find(1),
                             'custom_fields' => [{ 'name' => 'Ticket type', 'value' => 'Maintenance' }])

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal maintenance.id.to_s, Issue.find(1).custom_field_value(field)
  end

  def test_refuses_a_custom_field_the_user_cannot_set
    hidden = manager_only_issue_field

    result = update_issue_as(User.find(3), Issue.find(1),
                             'custom_fields' => [{ 'id' => hidden.id, 'value' => 'x' }])

    assert result[:isError]
    assert_match(/No custom field/, result[:content].first[:text])
  end

  def test_refuses_without_edit_issues_on_the_project
    Role.find(2).remove_permission!(:edit_issues)
    issue = Issue.find(4)

    result = update_issue_as(@user, issue, 'subject' => 'Nope')

    assert result[:isError]
    assert_match(/permission/i, result[:content].first[:text])
    assert_equal 'Issue on project 2', issue.reload.subject
  end

  def test_refuses_an_invisible_issue
    result = update_issue_as(User.find(3), Issue.find(4), 'subject' => 'Nope')

    assert result[:isError]
    assert_match(/No visible issue/, result[:content].first[:text])
    assert_equal 'Issue on project 2', Issue.find(4).subject
  end

  def test_assigns_by_user_id_and_returns_a_typed_assignee
    result = update_issue_as(@user, Issue.find(1), 'assigned_to' => 3)

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 3, Issue.find(1).assigned_to_id
    assert_equal({ id: 3, name: User.find(3).name, type: 'User' }, result[:structuredContent][:assigned_to])
  end

  def test_assigns_a_group_by_name_when_group_assignment_is_enabled
    Member.create!(principal: Group.find(10), project_id: 1, role_ids: [2])

    with_settings(issue_group_assignment: '1') do
      result = update_issue_as(@user, Issue.find(1), 'assigned_to' => 'A Team')

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      assert_equal 10, Issue.find(1).assigned_to_id
      assert_equal 'Group', result[:structuredContent][:assigned_to][:type]
    end
  end

  def test_refuses_a_group_when_group_assignment_is_disabled
    Member.create!(principal: Group.find(10), project_id: 1, role_ids: [2])

    with_settings(issue_group_assignment: '0') do
      result = update_issue_as(@user, Issue.find(1), 'assigned_to' => 'A Team')

      assert result[:isError]
      assert_match(/not an assignable user or group/, result[:content].first[:text])
    end
  end

  def test_adds_a_note_in_the_same_journal_as_the_changes
    issue = Issue.find(1)
    journals_before = issue.journals.count

    result = update_issue_as(@user, issue, 'subject' => 'With a note', 'notes' => 'Changed the subject')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue.reload
    assert_equal journals_before + 1, issue.journals.count
    journal = issue.journals.order(:id).last
    assert_equal 'Changed the subject', journal.notes
    assert(journal.details.any? { |detail| detail.prop_key == 'subject' })
    assert_equal journal.id, result[:structuredContent][:journal_id]
  end

  def test_adds_a_private_note
    result = update_issue_as(@user, Issue.find(1), 'notes' => 'Internal', 'private_notes' => true)

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert Issue.find(1).journals.order(:id).last.private_notes?
  end

  def test_refuses_a_private_note_without_set_notes_private
    result = update_issue_as(User.find(3), Issue.find(1), 'notes' => 'Internal', 'private_notes' => true)

    assert result[:isError]
  end

  def test_updates_planning_fields
    issue = Issue.find(1)

    result = update_issue_as(@user, issue,
                             'start_date' => '2026-01-05', 'due_date' => '2026-02-10', 'done_ratio' => 40,
                             'estimated_hours' => 7.5, 'category' => 'Recipes', 'fixed_version' => 3,
                             'is_private' => true)

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue.reload
    assert_equal Date.new(2026, 1, 5), issue.start_date
    assert_equal Date.new(2026, 2, 10), issue.due_date
    assert_equal 40, issue.done_ratio
    assert_equal 7.5, issue.estimated_hours
    assert_equal 'Recipes', issue.category.name
    assert_equal 3, issue.fixed_version_id
    assert issue.is_private?
    assert_equal '2026-01-05', result[:structuredContent][:start_date]
    assert_equal 'Recipes', result[:structuredContent][:category]
  end

  def test_clears_planning_fields_with_null
    issue = Issue.find(1)
    issue.update_columns(estimated_hours: 3.0, fixed_version_id: 3, category_id: 1)

    result = update_issue_as(@user, issue,
                             'start_date' => nil, 'due_date' => nil, 'estimated_hours' => nil,
                             'category' => nil, 'fixed_version' => nil)

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue.reload
    assert_nil issue.start_date
    assert_nil issue.due_date
    assert_nil issue.estimated_hours
    assert_nil issue.category
    assert_nil issue.fixed_version
  end

  def test_refuses_an_ambiguous_or_unknown_version_name
    # Version 4 is shared with the whole project tree and is also named 2.0.
    ambiguous = update_issue_as(@user, Issue.find(1), 'fixed_version' => '2.0')
    unknown = update_issue_as(@user, Issue.find(1), 'fixed_version' => 'Nope')

    assert_match(/Several versions/, ambiguous[:content].first[:text])
    assert_match(/No open version/, unknown[:content].first[:text])
  end

  def test_sets_and_removes_a_parent
    issue = Issue.find(1)

    result = update_issue_as(@user, issue, 'parent_issue_id' => 2)
    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 2, issue.reload.parent_id

    result = update_issue_as(@user, issue, 'parent_issue_id' => nil)
    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_nil issue.reload.parent_id
  end

  # Developers (role 2) lack set_issues_private; core would silently drop the
  # flag, so the tool refuses it instead.
  def test_refuses_a_field_the_user_cannot_set
    result = update_issue_as(User.find(3), Issue.find(1), 'is_private' => true)

    assert result[:isError]
    assert_match(/cannot set is_private/, result[:content].first[:text])
    assert_not Issue.find(1).is_private?
  end

  # The built-in Non member role also grants edit_issues in the fixtures, so it
  # is removed there too to leave the developer with edit_own_issues only.
  def test_edit_own_issues_allows_editing_only_your_own_issues
    Role.find(2).remove_permission!(:edit_issues)
    Role.find(4).remove_permission!(:edit_issues)
    Role.find(2).add_permission!(:edit_own_issues)
    developer = User.find(3)
    own = Issue.find(3)
    own.update_column(:author_id, developer.id)

    result = update_issue_as(developer, own, 'subject' => 'Own edit')
    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 'Own edit', own.reload.subject

    result = update_issue_as(developer, Issue.find(1), 'subject' => 'Not mine')
    assert result[:isError]
    assert_match(/permission/i, result[:content].first[:text])
    assert_not_equal 'Not mine', Issue.find(1).subject
  end

  private

  def update_issue_as(user, issue, attributes)
    User.current = user
    with_settings(notified_events: []) do
      call_as(user, 'update_issue', { 'issue_id' => issue.id }.merge(attributes))[:result]
    end
  ensure
    User.current = nil
  end

  def enumeration_issue_field
    field = IssueCustomField.create!(name: 'Ticket type', field_format: 'enumeration', is_for_all: true,
                                     tracker_ids: [1])
    %w[Feature Maintenance].each_with_index do |name, index|
      field.enumerations.create!(name: name, position: index + 1)
    end
    field
  end

  def manager_only_issue_field
    IssueCustomField.create!(name: 'Managers only', field_format: 'string', is_for_all: true,
                             tracker_ids: [1], visible: false, role_ids: [1])
  end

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
end
