# frozen_string_literal: true

module RedmineMcpPlugin
  module Tools
    class GetWikiPage < Base
      tool_name 'get_wiki_page'
      title 'Get wiki page'
      description 'Fetch the text of one wiki page, and optionally its attachment metadata.'
      permission :view_wiki_pages
      input_schema(
        'type' => 'object',
        'properties' => {
          'project' => { 'type' => %w[string integer],
                         'description' => 'Project identifier or numeric id.' },
          'title' => { 'type' => 'string', 'description' => 'Wiki page title.' },
          'include_attachments' => { 'type' => 'boolean',
                                     'description' => 'Include a paginated page of attachment metadata (not ' \
                                                      'content; read one with get_attachment). Defaults to false.' },
          'attachments_offset' => { 'type' => 'integer', 'minimum' => 0,
                                    'description' => 'Attachments to skip when paging the include. Defaults to 0.' },
          'attachments_limit' => { 'type' => 'integer', 'minimum' => 1,
                                   'description' => 'Maximum attachments to return, clamped by the server cap.' }
        },
        'required' => %w[project title],
        'additionalProperties' => false
      )

      private

      def perform(arguments)
        project = fetch_project(arguments['project'])
        wiki    = fetch_wiki(project)

        page = wiki.find_page(arguments['title'].to_s)
        raise ToolError, "No wiki page titled #{arguments['title'].inspect}" if page.nil? || !page.visible?(user)

        payload = {
          title: page.title,
          project_identifier: project.identifier,
          version: page.content&.version,
          text: page.content&.text,
          updated_on: iso(page.updated_on),
          # Unconditional, so a caller knows whether to page the metadata include.
          attachments_count: page.attachments.size
        }
        payload[:attachments] = attachments_page(page, arguments) if arguments['include_attachments'] == true
        payload
      end
    end
  end
end
