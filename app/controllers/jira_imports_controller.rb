require 'net/http'
require 'json'
require 'uri'

class JiraImportsController < ApplicationController
  accept_api_auth :new, :create

  MAX_URLS = 20
  JIRA_KEY = %r{(?:/browse/|/issues/|\A)([A-Z][A-Z0-9_]*-\d+)(?:[/?#]|\z)}

  class ImportError < StandardError; end

  before_action :find_project
  before_action :authorize_import

  # GET /projects/:project_id/issues/import_jira
  def new
    render partial: 'modal_content', layout: false
  end

  # POST /projects/:project_id/issues/import_jira
  # Réponse JSON pour l'interface et pour l'API : { success: [...], errors: [...] }
  def create
    urls = import_urls
    settings = Setting.plugin_redmine_jira_importer

    return render_json_error('Aucune URL ou clé Jira fournie.') if urls.empty?
    return render_json_error("Maximum #{MAX_URLS} tickets par import.") if urls.size > MAX_URLS
    return render_json_error('Configuration Jira incomplète (URL, utilisateur ou jeton).') if jira_config_missing?(settings)

    success = []
    errors = []
    urls.each do |url|
      issue = import_jira_issue(url, settings)
      success << { url: url, issue_id: issue.id, issue_subject: issue.subject }
    rescue ImportError => e
      errors << { url: url, error: e.message }
    rescue StandardError => e
      Rails.logger.error "Jira import failed for #{url}: #{e.class}: #{e.message}"
      errors << { url: url, error: 'Erreur inattendue, voir les journaux Redmine.' }
    end

    render json: { success: success, errors: errors }
  end

  private

  def find_project
    @project = Project.find_by_identifier(params[:project_id]) || Project.find(params[:project_id])
  rescue ActiveRecord::RecordNotFound
    render_404
  end

  def authorize_import
    render_403 unless User.current.allowed_to?(:import_from_jira, @project, global: true)
  end

  def render_json_error(message)
    render json: { error: message }, status: :unprocessable_entity
  end

  def import_urls
    raw = params[:jira_urls].presence || params[:jira_url]
    Array(raw).flat_map { |value| value.to_s.split(/\r?\n/) }.map(&:strip).reject(&:blank?)
  end

  def jira_config_missing?(settings)
    settings['jira_url'].blank? || settings['jira_username'].blank? || settings['jira_api_token'].blank?
  end

  def jira_key_from(value)
    value.to_s[JIRA_KEY, 1]
  end

  def import_jira_issue(url, settings)
    key = jira_key_from(url)
    raise ImportError, "URL ou clé Jira invalide : #{url}" unless key

    numero_name = settings['custom_field_key'].presence || 'ExtNumero'
    url_name = settings['custom_field_url'].presence || 'ExtURL'
    numero_field = custom_field(numero_name)
    raise ImportError, "Champ personnalisé « #{numero_name} » introuvable." unless numero_field

    existing_id = existing_issue_id(numero_field, key)
    raise ImportError, "Déjà importé : ticket ##{existing_id} (#{key})." if existing_id

    jira = fetch_jira_issue(key, settings)
    fields = jira['fields'] || {}

    tracker = @project.trackers.first
    raise ImportError, 'Aucun tracker disponible dans ce projet.' unless tracker

    issue = Issue.new(
      project: @project,
      tracker: tracker,
      subject: "#{jira['key'] || key}:#{fields['summary']}",
      description: convert_description(jira, key),
      author: User.current,
      assigned_to: map_user(fields['assignee'], settings),
      status: map_status(fields['status'], settings, tracker),
      priority: map_priority(fields['priority']),
      due_date: parse_date(fields['duedate'])
    )

    values = { numero_field.id => key }
    url_field = custom_field(url_name)
    values[url_field.id] = jira_browse_url(url, key, settings) if url_field
    issue.custom_field_values = values

    unless issue.available_custom_fields.include?(numero_field)
      raise ImportError, "« #{numero_name} » n'est pas activé pour ce tracker dans ce projet."
    end

    save_issue!(issue)
    add_comments(issue, fields['comment'], settings)
    issue
  end

  def save_issue!(issue)
    issue.save!
  rescue ActiveRecord::RecordInvalid
    raise ImportError, issue.errors.full_messages.to_sentence
  end

  def custom_field(name)
    IssueCustomField.find_by(name: name)
  end

  def existing_issue_id(field, key)
    Issue.joins(:custom_values)
         .where(project_id: @project.id, custom_values: { custom_field_id: field.id, value: key })
         .pick(:id)
  end

  def jira_browse_url(url, key, settings)
    return url if url.match?(%r{\Ahttps?://}i)

    "#{settings['jira_url'].to_s.chomp('/')}/browse/#{key}"
  end

  def fetch_jira_issue(key, settings)
    uri = URI("#{settings['jira_url'].to_s.chomp('/')}/rest/api/2/issue/#{key}")
    uri.query = URI.encode_www_form(fields: '-attachment')

    request = Net::HTTP::Get.new(uri)
    request.basic_auth(settings['jira_username'], settings['jira_api_token'])
    request['Accept'] = 'application/json'

    response = Net::HTTP.start(uri.hostname, uri.port,
                               use_ssl: uri.scheme == 'https',
                               open_timeout: 10, read_timeout: 30) do |http|
      http.request(request)
    end

    case response.code
    when '200' then JSON.parse(response.body)
    when '404' then raise ImportError, "Ticket Jira introuvable : #{key}."
    when '401', '403' then raise ImportError, "Accès Jira refusé (HTTP #{response.code}) : vérifier le compte et le jeton."
    else raise ImportError, "Jira a répondu HTTP #{response.code}."
    end
  rescue JSON::ParserError, SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError => e
    raise ImportError, "Jira injoignable (#{e.class.name.demodulize})."
  end

  def add_comments(issue, comment_block, settings)
    Array(comment_block && comment_block['comments']).each do |comment|
      author = comment['author'] || {}
      journal = issue.journals.new(
        user: map_user(author, settings),
        notes: "#{comment['body']} original author:#{author['displayName']}",
        created_on: parse_time(comment['created'])
      )
      journal.save!
    end
  end

  def convert_description(jira, key)
    fields = jira['fields'] || {}
    lines = ['', '---', '*Imported from Jira*', "* Jira Key: #{jira['key'] || key}"]
    lines << "* Reporter: #{fields['reporter']['displayName']}" if fields['reporter']
    lines << "* Created: #{fields['created']}"
    "#{fields['description']}\n#{lines.join("\n")}"
  end

  def map_user(jira_user, settings)
    return User.current unless jira_user

    email = jira_user['emailAddress']
    mapped_id = (settings['user_mapping'] || {})[email]
    mapped = mapped_id && User.find_by(id: mapped_id)
    return mapped if mapped

    user = EmailAddress.find_by(address: email)&.user
    user&.status == User::STATUS_ACTIVE ? user : User.current
  end

  def map_status(jira_status, settings, tracker)
    mapped_id = jira_status && (settings['status_mapping'] || {})[jira_status['name']]
    (mapped_id && IssueStatus.find_by(id: mapped_id)) || tracker.default_status
  end

  def map_priority(jira_priority)
    (jira_priority && IssuePriority.find_by(name: jira_priority['name'])) || IssuePriority.default
  end

  def parse_date(value)
    Date.parse(value) if value.present?
  rescue ArgumentError, TypeError
    nil
  end

  def parse_time(value)
    Time.parse(value) if value.present?
  rescue ArgumentError, TypeError
    nil
  end
end
