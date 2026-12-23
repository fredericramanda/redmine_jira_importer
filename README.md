# Redmine Jira Importer Plugin

A Redmine plugin to import issues from Jira.

## Requirements

| Name               | requirement                      |
| -------------------|----------------------------------|
| `Redmine` version  | >= 4.0                           |
| `Ruby` version     | >= 2.4                           |

## Installation

1.  Clone the repository into your Redmine `plugins` directory:
    ```shell
    cd {REDMINE_ROOT}
    git clone https://github.com/fredericramanda/redmine_jira_importer.git plugins/redmine_jira_importer
    ```

2.  Install the required gems:
    ```shell
    cd {REDMINE_ROOT}
    bundle install
    ```

3.  Run the database migrations:
    ```shell
    bundle exec rake redmine:plugins:migrate RAILS_ENV=production
    ```

4.  Restart your Redmine application server.

## Configuration

1.  Go to `Administration -> Plugins` and configure the `Redmine Jira Importer` plugin.
2.  Enter your Jira instance URL, username, and API token.
3.  Configure the user and status mappings.

## Usage

1.  Go to a project's `Issues` tab.
2.  Click on the `Import Jira` button.
3.  Paste the Jira issue URLs into the text area (one per line).
4.  Click `Import`.

## Features

*   Import Jira issues into Redmine (URLs or keys, up to 20 per request).
*   Map Jira users to Redmine users.
*   Map Jira statuses to Redmine statuses.
*   Fetches issue details like summary, description, assignee, priority, due date and comments.
*   Stores the Jira key and URL in two issue custom fields (`ExtNumero`, `ExtURL` by default, configurable in the settings). Both fields must be enabled for the tracker and project.
*   Refuses to import a key already present in the project.

## API

`POST /projects/:project_id/issues/import_jira.json` with an API key (or the `jira_urls` form field, one URL or key per line).

Response, HTTP 200:

    { "success": [{ "url": "...", "issue_id": 123, "issue_subject": "..." }],
      "errors":  [{ "url": "...", "error": "..." }] }

Global errors (no URL, too many URLs, incomplete Jira configuration) return HTTP 422 with `{ "error": "..." }`.
The user needs the `import_from_jira` permission and the `jira_importer` module enabled on the project.

## License

This plugin is licensed under the terms of the MIT License.
