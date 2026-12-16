# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers assigning issues to other users and groups through the mounted MCP
# server: display-name references, ambiguity handling, typed assignee output,
# assignment filtering in search, and assignable-principal discovery.
class RedmineMcpPluginAssigneeTest < ActiveSupport::TestCase
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :groups_users, :issues, :issue_statuses, :issue_categories, :trackers,
           :enumerations, :enabled_modules, :journals, :journal_details, :versions,
           :custom_fields, :custom_fields_projects, :custom_fields_trackers, :custom_values,
           :workflows, :projects_trackers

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

  # --- update_issue display-name references ---------------------------------

  def test_update_assigns_by_display_name
    result = update_issue_as(Issue.find(1), 'assigned_to' => 'dave lopper')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 3, Issue.find(1).assigned_to_id
    assert_equal({ id: 3, name: 'Dave Lopper', type: 'User' }, result[:structuredContent][:assigned_to])
  end

  def test_update_refuses_an_ambiguous_display_name_and_lists_the_ids
    duplicate = create_user_with_name('Dave', 'Lopper', 'dlopper_dup')
    add_member(duplicate)

    result = update_issue_as(Issue.find(1), 'assigned_to' => 'Dave Lopper')

    assert result[:isError]
    text = result[:content].first[:text]
    assert_match(/matches several principals/, text)
    assert_match(/id #{duplicate.id}/, text)
    assert_match(/id 3/, text)
    assert_nil Issue.find(1).assigned_to_id
  end

  # --- create_issue ---------------------------------------------------------

  def test_create_assigns_another_user_by_display_name
    result = create_issue_as('assigned_to' => 'Dave Lopper')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issue = Issue.find(result[:structuredContent][:id])
    assert_equal 3, issue.assigned_to_id
    assert_equal({ id: 3, name: 'Dave Lopper', type: 'User' }, result[:structuredContent][:assigned_to])
  end

  def test_create_assigns_a_group_by_name
    add_group_member

    with_settings(issue_group_assignment: '1') do
      result = create_issue_as('assigned_to' => 'A Team')

      assert_not result[:isError], result[:content]&.first&.dig(:text)
      issue = Issue.find(result[:structuredContent][:id])
      assert_equal 10, issue.assigned_to_id
      assert_equal 'Group', result[:structuredContent][:assigned_to][:type]
    end
  end

  def test_create_without_assigned_to_leaves_the_assignee_unset
    result = create_issue_as

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_nil Issue.find(result[:structuredContent][:id]).assigned_to_id
    assert_nil result[:structuredContent][:assigned_to]
  end

  def test_create_refuses_an_unknown_assignee
    assert_no_difference 'Issue.count' do
      result = create_issue_as('assigned_to' => 'nobody')

      assert result[:isError]
      assert_match(/not an assignable user or group/, result[:content].first[:text])
    end
  end

  # --- search_issues assignment filter --------------------------------------

  def test_search_filters_by_another_users_login
    result = call_as(@user, 'search_issues', 'assigned_to' => 'dlopper')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    issues = result[:structuredContent][:issues]
    assert issues.present?
    assert(issues.all? { |issue| issue[:assigned_to] == { id: 3, name: 'Dave Lopper', type: 'User' } })
  end

  def test_search_filters_by_group_name
    add_group_member
    Issue.find(1).update_column(:assigned_to_id, 10)

    result = call_as(@user, 'search_issues', 'assigned_to' => 'A Team', 'status' => 'all')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    ids = result[:structuredContent][:issues].pluck(:id)
    assert_includes ids, 1
    assert(result[:structuredContent][:issues].all? { |issue| issue[:assigned_to][:type] == 'Group' })
  end

  def test_search_refuses_an_unknown_assignee
    result = call_as(@user, 'search_issues', 'assigned_to' => 'nobody')[:result]

    assert result[:isError]
    assert_match(/not a visible user or group/, result[:content].first[:text])
  end

  # --- list_assignable_principals -------------------------------------------

  def test_lists_project_members_by_name_and_login
    result = call_as(@user, 'list_assignable_principals', 'project' => 'ecookbook')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    dlopper = result[:structuredContent][:principals].find { |principal| principal[:id] == 3 }
    assert_equal 'dlopper', dlopper[:login]
    assert_equal 'Dave Lopper', dlopper[:name]
    assert_equal 'User', dlopper[:type]
  end

  def test_lists_groups_only_when_group_assignment_is_enabled
    add_group_member

    with_settings(issue_group_assignment: '0') do
      hidden = call_as(@user, 'list_assignable_principals', 'project' => 'ecookbook')[:result]
      assert(hidden[:structuredContent][:principals].none? { |principal| principal[:type] == 'Group' })
    end

    with_settings(issue_group_assignment: '1') do
      shown = call_as(@user, 'list_assignable_principals', 'project' => 'ecookbook')[:result]
      assert(shown[:structuredContent][:principals].any? { |principal| principal[:id] == 10 })
    end
  end

  def test_filters_by_name_or_login
    result = call_as(@user, 'list_assignable_principals', 'project' => 'ecookbook', 'name' => 'dlopper')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal [3], result[:structuredContent][:principals].pluck(:id)
  end

  def test_narrows_by_tracker
    result = call_as(@user, 'list_assignable_principals', 'project' => 'ecookbook', 'tracker' => 'Bug')[:result]

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert result[:structuredContent][:principals].present?
  end

  def test_rejects_an_unknown_tracker
    result = call_as(@user, 'list_assignable_principals', 'project' => 'ecookbook', 'tracker' => 'Nope')[:result]

    assert result[:isError]
    assert_match(/no tracker matching/, result[:content].first[:text])
  end

  def test_rejects_an_unknown_project
    result = call_as(@user, 'list_assignable_principals', 'project' => 'nope')[:result]

    assert result[:isError]
    assert_match(/No visible project/, result[:content].first[:text])
  end

  def test_paginates_results
    result = call_as(@user, 'list_assignable_principals',
                     'project' => 'ecookbook', 'limit' => 1)[:result]

    payload = result[:structuredContent]
    assert_equal 1, payload[:returned]
    assert_equal payload[:total_count] > 1, payload[:has_more]
  end

  private

  def update_issue_as(issue, attributes)
    User.current = @user
    with_settings(notified_events: []) do
      call_as(@user, 'update_issue', { 'issue_id' => issue.id }.merge(attributes))[:result]
    end
  ensure
    User.current = nil
  end

  def create_issue_as(extra = {})
    arguments = { 'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'MCP assignment' }.merge(extra)
    User.current = @user
    with_settings(notified_events: []) do
      call_as(@user, 'create_issue', arguments)[:result]
    end
  ensure
    User.current = nil
  end

  def add_group_member
    Member.create!(principal: Group.find(10), project_id: 1, role_ids: [2])
  end

  def add_member(user)
    Member.create!(principal: user, project_id: 1, role_ids: [2])
  end

  def create_user_with_name(firstname, lastname, login)
    User.create!(login: login, firstname: firstname, lastname: lastname,
                 mail: "#{login}@example.com", status: Principal::STATUS_ACTIVE)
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
