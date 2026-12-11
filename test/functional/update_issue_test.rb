# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers editing an existing issue through the mounted MCP server: standard
# fields, custom fields, ownership visibility, and per-project edit_issues.
class RedmineMcpPluginUpdateIssueTest < ActiveSupport::TestCase
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :enumerations, :enabled_modules,
           :journals, :journal_details, :custom_fields, :custom_fields_projects,
           :custom_fields_trackers, :custom_values, :workflows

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
