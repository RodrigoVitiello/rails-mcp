#!/usr/bin/env ruby
# frozen_string_literal: true

# rails-console MCP server
#
# A stdlib-only MCP (Model Context Protocol) stdio server that boots the Rails
# app in the current working directory and exposes rails-console-like eval
# tools. Run it from a Rails app root, under that app's bundle:
#
#   bundle exec ruby /path/to/rails_console_mcp.rb
#
# Tools:
#   query   - read-only eval (adapter-level write prevention + rolled-back transaction)
#   execute - eval with writes allowed and committed
#
# Being stdlib-only (json, stringio, timeout) is what lets this run inside any
# app's bundle without a Gemfile change.

require 'json'
require 'stringio'
require 'timeout'

# fd 1 is the JSON-RPC channel. Keep a private handle to it and point fd 1 at
# stderr so nothing else (Rails boot output, C-level writes, subprocesses) can
# corrupt the protocol stream.
REAL_STDOUT = $stdout.dup
REAL_STDOUT.sync = true
$stdout.reopen($stderr)
$stdout.sync = true

class RailsConsoleMCP
  PROTOCOL_VERSION = '2024-11-05'
  SERVER_INFO = { name: 'rails-console', version: '1.0.0' }.freeze
  EVAL_TIMEOUT = Integer(ENV.fetch('RAILS_MCP_TIMEOUT', 30))
  MAX_SECTION_CHARS = 5_000

  SHARED_SEMANTICS = 'The code is evaluated in the booted Rails app ' \
    '(like a rails console): all models, services, etc. are available. The value of the last ' \
    'expression is returned via #inspect (ActiveRecord relations render their first ~10 rows); ' \
    'use puts for additional output. Each call is a fresh context - local variables do NOT ' \
    'persist between calls, so every snippet must be self-contained. Code changes on disk are ' \
    'picked up automatically. The first call may take a while (Rails boot).'

  TOOLS = [
    {
      name: 'query',
      description: 'Run READ-ONLY Ruby code in this Rails application to answer questions ' \
        "about its data. #{SHARED_SEMANTICS} Database writes are blocked at the adapter " \
        'level and everything runs inside a rolled-back transaction; if you need to mutate ' \
        'data, use the execute tool instead.',
      inputSchema: {
        type: 'object',
        properties: { code: { type: 'string', description: 'Ruby code to evaluate' } },
        required: ['code']
      }
    },
    {
      name: 'execute',
      description: 'Run Ruby code in this Rails application with database writes ALLOWED ' \
        "and COMMITTED. Only use when mutation is actually needed. #{SHARED_SEMANTICS}",
      inputSchema: {
        type: 'object',
        properties: { code: { type: 'string', description: 'Ruby code to evaluate' } },
        required: ['code']
      }
    }
  ].freeze

  def initialize
    @boot_error = nil
    @boot_thread = Thread.new { boot_rails }
  end

  def serve
    while (line = $stdin.gets)
      line = line.strip
      next if line.empty?

      begin
        message = JSON.parse(line)
      rescue JSON::ParserError => e
        reply_error(nil, -32_700, "Parse error: #{e.message}")
        next
      end

      handle(message)
    end
  end

  private

  # --- Rails boot ---------------------------------------------------------

  def boot_rails
    environment_file = File.expand_path('config/environment.rb', Dir.pwd)
    unless File.exist?(environment_file)
      raise "No config/environment.rb in #{Dir.pwd} - this server must be launched " \
            'from a Rails application root (check the cwd of the MCP registration).'
    end

    ENV['RAILS_ENV'] ||= 'development'
    raise 'Refusing to boot with RAILS_ENV=production.' if ENV['RAILS_ENV'] == 'production'

    require environment_file

    raise 'Refusing to run against a production Rails environment.' if Rails.env.production?
  rescue Exception => e # rubocop:disable Lint/RescueException -- boot failures must not kill the server
    @boot_error = e
  end

  def booted?
    @boot_thread.join
    @boot_error.nil?
  end

  # --- JSON-RPC dispatch --------------------------------------------------

  def handle(message)
    id = message['id']
    method = message['method']

    case method
    when 'initialize'
      reply(id, {
        protocolVersion: message.dig('params', 'protocolVersion') || PROTOCOL_VERSION,
        capabilities: { tools: {} },
        serverInfo: SERVER_INFO
      })
    when 'ping'
      reply(id, {})
    when 'tools/list'
      reply(id, { tools: TOOLS })
    when 'tools/call'
      handle_tool_call(id, message['params'] || {})
    else
      # Notifications (no id) are fire-and-forget; only reply to requests.
      reply_error(id, -32_601, "Method not found: #{method}") unless id.nil?
    end
  end

  def handle_tool_call(id, params)
    name = params['name']
    code = params.dig('arguments', 'code').to_s

    unless %w[query execute].include?(name)
      reply_error(id, -32_602, "Unknown tool: #{name}")
      return
    end

    unless booted?
      reply_tool_error(id, "Rails failed to boot:\n#{format_exception(@boot_error)}")
      return
    end

    if code.strip.empty?
      reply_tool_error(id, "Missing required argument 'code'.")
      return
    end

    result, output = run_code(code, readonly: name == 'query')
    reply_tool_text(id, format_success(result, output))
  rescue Exception => e # rubocop:disable Lint/RescueException -- user code can raise anything (SystemExit, Timeout, ...)
    reply_tool_error(id, format_exception(e))
  end

  # --- Code evaluation ----------------------------------------------------

  def run_code(code, readonly:)
    reload_if_code_changed

    captured = StringIO.new
    previous_stdout = $stdout
    $stdout = captured
    result = nil

    begin
      Timeout.timeout(EVAL_TIMEOUT) do
        Rails.application.reloader.wrap do
          if readonly
            ActiveRecord::Base.while_preventing_writes do
              ActiveRecord::Base.transaction do
                result = evaluate(code)
                raise ActiveRecord::Rollback
              end
            end
          else
            result = evaluate(code)
          end
        end
      end
    ensure
      $stdout = previous_stdout
    end

    [result, captured.string]
  end

  # The app's own reloaders (EventedFileUpdateChecker/listen) don't fire
  # reliably in this headless process, so poll mtimes ourselves and force a
  # reload only when something under the autoload paths actually changed.
  def reload_if_code_changed
    return unless Rails.application.config.reloading_enabled?

    @code_watcher ||= ActiveSupport::FileUpdateChecker.new(
      [], Rails.application.autoloaders.main.dirs.map(&:to_s).index_with { ['rb'] }
    ) { Rails.application.reloader.reload! }
    @code_watcher.execute_if_updated
  end

  def evaluate(code)
    eval(code, fresh_binding, '(rails-console-mcp)') # rubocop:disable Security/Eval -- eval is the product
  end

  def fresh_binding
    Object.new.instance_eval { binding }
  end

  # --- Result formatting --------------------------------------------------

  def format_success(result, output)
    inspected = begin
      result.inspect
    rescue Exception => e # rubocop:disable Lint/RescueException
      "#<uninspectable #{result.class}: #{e.class}: #{e.message}>"
    end

    sections = []
    sections << truncate(output) unless output.empty?
    sections << "=> #{truncate(inspected)}"
    sections.join("\n")
  end

  def format_exception(error)
    text = "#{error.class}: #{error.message}"
    if error.class.name == 'ActiveRecord::ReadOnlyError'
      text << "\n\nThe query tool is read-only. Use the execute tool if you actually need to write."
    elsif error.is_a?(Timeout::Error)
      text << "\n\nEvaluation exceeded #{EVAL_TIMEOUT}s. Narrow the query or raise RAILS_MCP_TIMEOUT."
    end
    backtrace = Array(error.backtrace).first(10)
    text << "\n#{backtrace.join("\n")}" unless backtrace.empty?
    truncate(text)
  end

  def truncate(text, limit = MAX_SECTION_CHARS)
    return text if text.length <= limit

    "#{text[0, limit]}... (truncated, #{text.length} chars total)"
  end

  # --- JSON-RPC replies ---------------------------------------------------

  def reply_tool_text(id, text, is_error: false)
    reply(id, { content: [{ type: 'text', text: text }], isError: is_error })
  end

  def reply_tool_error(id, text)
    reply_tool_text(id, text, is_error: true)
  end

  def reply(id, result)
    send_message(jsonrpc: '2.0', id: id, result: result)
  end

  def reply_error(id, code, message)
    send_message(jsonrpc: '2.0', id: id, error: { code: code, message: message })
  end

  def send_message(message)
    REAL_STDOUT.puts(JSON.generate(message))
  end
end

RailsConsoleMCP.new.serve if $PROGRAM_NAME == __FILE__
