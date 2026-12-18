# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers the own-note editing tool through the mounted MCP server: ownership,
# per-project permission, note visibility, and the explicit private toggle.
class RedmineMcpPluginIssueNoteEditingTest < ActiveSupport::TestCase
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :enumerations, :enabled_modules,
           :journals, :journal_details

  def setup
    Setting.plugin_redmine_mcp_plugin = RedmineMcpPlugin::Settings::DEFAULTS.merge('read_only' => '0')
    Setting.clear_cache
    @user = User.find(2)
    @own_note = Journal.find(2)
    Role.find(1).add_permission!(:edit_own_issue_notes, :set_notes_private)
  end

  def teardown
    Setting.clear_cache
  end

  def test_edits_own_note_text
    result = call_tool('journal_id' => @own_note.id, 'notes' => 'Updated note')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_equal 'Updated note', @own_note.reload.notes
    assert_equal @user.id, @own_note.updated_by_id
    assert_equal @own_note.id, result[:structuredContent][:journal_id]
    assert_equal @own_note.journalized_id, result[:structuredContent][:issue_id]
  end

  def test_toggles_private_flag_in_both_directions
    @own_note.update_column(:private_notes, false)

    result = call_tool('journal_id' => @own_note.id, 'notes' => 'Private now', 'private' => true)
    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert @own_note.reload.private_notes?
    assert result[:structuredContent][:private_notes]

    result = call_tool('journal_id' => @own_note.id, 'notes' => 'Public now', 'private' => false)
    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert_not @own_note.reload.private_notes?
  end

  def test_omitting_private_preserves_the_existing_flag
    @own_note.update_column(:private_notes, true)

    result = call_tool('journal_id' => @own_note.id, 'notes' => 'Text only')

    assert_not result[:isError], result[:content]&.first&.dig(:text)
    assert @own_note.reload.private_notes?
  end

  def test_private_toggle_requires_set_notes_private
    tool = RedmineMcpPlugin::Tools::EditOwnIssueNote

    assert_includes tool.required_permissions('private' => true), :set_notes_private
    assert_includes tool.required_permissions('private' => false), :set_notes_private
    assert_not_includes tool.required_permissions({}), :set_notes_private
  end

  def test_refuses_to_edit_another_users_note
    other_note = Journal.find(1)

    result = call_tool('journal_id' => other_note.id, 'notes' => 'Hijacked')

    assert result[:isError]
    assert_match(/own notes/, result[:content].first[:text])
    assert_not_equal 'Hijacked', other_note.reload.notes
  end

  # jsmith has edit_own_issue_notes through Manager on eCookbook but only
  # Developer on OnlineStore, so the role-level tool check passes while the
  # per-project check must still refuse.
  def test_refuses_own_note_without_permission_on_the_project
    note = Journal.new(journalized: Issue.find(4), user: @user, notes: 'OnlineStore note')
    note.notify = false
    note.save!

    result = call_tool('journal_id' => note.id, 'notes' => 'Nope')

    assert result[:isError]
    assert_match(/permission/i, result[:content].first[:text])
    assert_equal 'OnlineStore note', note.reload.notes
  end

  def test_refuses_blank_replacement_text
    result = call_tool('journal_id' => @own_note.id, 'notes' => '   ')

    assert result[:isError]
    assert_match(/notes must not be empty/, result[:content].first[:text])
    assert_equal 'Some notes with Redmine links: #2, r2.', @own_note.reload.notes
  end

  def test_refuses_an_invisible_or_missing_journal
    result = call_tool('journal_id' => 0, 'notes' => 'Nope')

    assert result[:isError]
    assert_match(/No visible issue note/, result[:content].first[:text])
  end

  private

  def call_tool(arguments)
    server = RedmineMcpPlugin::McpServer.build(
      tools: RedmineMcpPlugin::Registry.all.select { |tool| tool.available_to?(@user, oauth_scopes: nil) },
      server_context: { user: @user, auth: { mode: :api_key } }
    )
    server.handle(
      { jsonrpc: '2.0', id: 1, method: 'tools/call',
        params: { name: 'edit_own_issue_note', arguments: arguments } }
    )[:result]
  end
end
