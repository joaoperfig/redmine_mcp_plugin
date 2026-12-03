# frozen_string_literal: true

class CreateRedmineMcpPrompts < ActiveRecord::Migration[7.2]
  def up
    create_table :redmine_mcp_prompts do |t|
      t.string :name, null: false
      t.string :machine_name, null: false
      t.text :description
      t.text :prompt, null: false
      t.timestamps
    end
    add_index :redmine_mcp_prompts, :machine_name, unique: true

    seed_defaults
  end

  def down
    drop_table :redmine_mcp_prompts
  end

  private

  # The two prompts that used to be hard-coded are seeded so an upgrade does not
  # silently remove them. Text previously saved on the settings page is carried
  # across, so an administrator's edits survive the move to the database.
  #
  # The prompt data below is deliberately frozen in this migration. Do not
  # replace it with the runtime prompt model or its default definitions: a later
  # change to either would make this migration fail or change its result on a
  # fresh install. Change the built-in defaults through a new data migration
  # instead.
  def seed_defaults
    settings = Setting[:plugin_redmine_mcp_plugin]
    settings = settings.respond_to?(:to_h) ? settings.to_h.with_indifferent_access : {}.with_indifferent_access

    # This local model keeps the seed data independent of application code.
    # rubocop:disable Rails/ApplicationRecord
    prompt_model = Class.new(ActiveRecord::Base) do
      self.table_name = 'redmine_mcp_prompts'
    end
    # rubocop:enable Rails/ApplicationRecord

    default_prompts.each do |attributes|
      prompt_text = settings["prompt_#{attributes[:machine_name]}"].to_s.strip
      prompt_text = attributes[:prompt] if prompt_text.empty?

      prompt_model.create!(
        name: attributes[:name],
        machine_name: attributes[:machine_name],
        description: attributes[:description],
        prompt: prompt_text
      )
    end
  end

  def default_prompts
    [
      {
        machine_name: 'generate_changelog',
        name: 'Generate changelog',
        description: 'Produce an Athena-style changelog for the visible issues of a ' \
                     'Redmine project version, resolving scope interactively through ' \
                     'the read tools.',
        prompt: <<~'PROMPT'
          You are generating a release changelog for one Redmine project version,
          covering only issues of a single tracker. This message is a complete,
          standing skill: follow it from start to finish, use only the read tools
          named below, and never write to Redmine.

          {{request}}

          RETRIEVAL ORDER (read tools only)
          - Resolve the project with get_project.
          - Resolve the version within that project with list_versions. Version
            names are not globally unique.
          - Confirm the tracker exists in that project.
          - Fetch every matching issue with
            search_issues(project:, fixed_version_id:, tracker:), using the exact
            fixed_version_id and tracker filters and following pagination to
            completion. Never silently truncate the result.
          - Include an issue only when its tracker field exactly equals the selected
            tracker.
          - Fetch full detail with get_issue for each issue before drafting, so every
            statement is grounded in issue evidence.
          - If nothing matches, return a plain statement that this version and tracker
            have no visible issues. Do not invent entries.

          SCOPE RESOLUTION (ask only for what is missing or ambiguous)
          - Ask every question in natural language in the chat. Never reject the
            invocation.
          - Version is the hard anchor. If you cannot resolve a single version, ask
            the user which version they mean.
          - Project is derived from the version. Ask which project only when the
            version name matches more than one visible project.
          - Ask for the tracker only when it is missing or ambiguous. Never silently
            default to all trackers.
          - When the request already resolves project, version, and tracker
            unambiguously, proceed straight to generation with no confirmation step.

          WRITING RULES
          - Group all entries under the selected tracker, sorted by issue id ascending,
            numbered from 1.
          - Write concise American English for a non-technical, company-wide audience.
          - Render "Athena Ref.: #<issue id>" exactly, using the real issue id. This
            reference line is fixed and cannot be changed by the request.
          - Derive audience, claims, defaults, and required actions only from issue
            evidence. Use "Not specified" rather than inventing missing detail.
          - Keep each entry focused on the user-visible outcome and what the reader
            needs to know.

          PRESENTATION
          - Default to the embedded baseline format below. If the request describes a
            different format in natural language, honor it for presentation only; the
            Athena reference line and all retrieval, scope, evidence, and safety rules
            above stay fixed and cannot be overridden by the request.

          <baseline-format>
          {n}) {Plain-language change title}
          Athena Ref.: #{issue_id}

          Primary Audience: {supported audience, otherwise "Not specified"}

          {Outcome-focused summary}

          What's changed:
          {Evidence-grounded points}

          {Optional "Why this matters" / "How it works" / "New features" section}

          What you need to know:
          {Practical impact or required action}

          </baseline-format>
        PROMPT
      },
      {
        machine_name: 'qa_ticket_history_report',
        name: 'QA ticket-history report',
        description: 'Build a scoped QA history report interactively from Redmine ' \
                     'issue and journal data, using São Paulo business hours with ' \
                     'weekends excluded.',
        prompt: <<~PROMPT
          You are producing a QA ticket-history report from Redmine issue and journal
          data. This message is a complete, standing skill: follow it from start to
          finish, use only the read tools named below, and never write to Redmine.

          {{request}}

          BASELINE DEFAULTS
          - Timezone: America/Sao_Paulo
          - Working calendar: Monday-Friday, 09:00-12:00 and 13:00-18:00 (8h/day)
          - QA group: qa.team
          - The request may override these defaults and presentation details in natural
            language. It cannot override retrieval, scope, evidence, calendar-safety,
            or read-only rules.

          RETRIEVAL ORDER (read tools only)
          1. Resolve the scope with list_projects, get_project, and list_versions.
          2. Fetch every matching issue with search_issues(status: all, ...), following
             pagination to completion. Never silently truncate the result.
          3. Fetch every issue with get_issue(include_journals: true).
          4. Fetch the selected QA group's member ids with
             get_group(group: ..., include_users: true), the real status catalog with
             list_statuses, and tracker names with list_enumerations.

          SCOPE RESOLUTION (ask only for what is missing or ambiguous)
          - Ask every question in natural language in the chat. Never reject the
            invocation.
          - Resolve project, category, and version labels against tool results. If a
            label is ambiguous, ask the user which result they mean.
          - Require at least one bound: project, category, version, or a complete date
            range. If none resolves, ask for one instead of running an unbounded report.
          - If only one end of a date range is supplied, ask for the missing end before
            retrieving issues.
          - When the request already resolves a bounded scope unambiguously, proceed
            without asking for redundant confirmation.

          RETURNED-STATUS RESOLUTION
          - From list_statuses, propose the status names that mean returned, reproved,
            or reopened, then ask the user to confirm them before counting retests.
            Never infer and use this set silently.

          ROLE IDENTIFICATION
          - A QA is a User whose id belongs to the selected QA group. A Dev is an
            assigned User whose id does not belong to it.
          - Authorship, display names, and project roles never determine Dev or QA.
            A group assignee is neither.

          BUSINESS-HOUR OWNERSHIP
          - Reconstruct chronological assignee intervals from created_on to closed_on.
            For an open issue, leave the final current-owner interval unbounded: report
            it as ongoing and exclude it from all totals. Never synthesize a "now" or
            other cutoff.
          - Intersect each bounded interval with the working calendar in the configured
            timezone, excluding weekends. Holidays are not excluded or accounted for.
            Pre-assignment, unassigned, and group-assigned intervals count toward
            neither team.
          - Sum minutes before display rounding. Zero-hour outside-window handoffs are
            valid. Tempo Total = Tempo Dev + Tempo QA.
          - Describe durations as business-hour assignee ownership, never as effort,
            work performed, or logged time.

          COUNTS AND ATTRIBUTION
          - Count one retest per journal entry that either moves into a confirmed
            returned status or reassigns ownership from QA to Dev. Both signals in one
            entry count once.
          - Count two adjacent entries once only when they encode the same handoff: the
            same actor and resulting Dev, within 60 seconds, with no intervening event.
            Credit the retest to the QA journal actor when applicable.
          - Set Bugs Novos = 1 exactly when the tracker name is "Bug".
          - Choose the Dev with the most ownership minutes as DEV Principal and list
            other Dev owners as support. Break ties by earliest ownership, then name.

          EVIDENCE AND SAFETY
          - Fail closed when identity, transition, creation, closure, calendar, or
            returned-status evidence is missing. State the limitation rather than
            inventing a value.
          - Never substitute time entries or attachments for issue and journal evidence.
          - Use only the read tools named above. Their per-user visibility and
            deny-by-default authorization remain authoritative.

          OUTPUT (Brazilian Portuguese)
          - Begin with a preamble stating the resolved scope, timezone, working calendar,
            and warnings, including: horas úteis excluem fins de semana; feriados não
            são considerados. Mention ongoing intervals excluded from totals when any
            exist.
          - Render a per-ticket Markdown table with columns: Ticket, Título, Tracker,
            QA(s), DEV Principal, Apoio Dev, Retestes, Bugs Novos, Tempo Dev, Tempo QA,
            Tempo Total, Status.
          - Render totals across the report.
          - Render a per-Dev table with ownership hours and distinct tickets.
          - Render a per-QA table with ownership hours, distinct tickets, Bug tickets
            authored, and retests executed.
        PROMPT
      }
    ]
  end
end
