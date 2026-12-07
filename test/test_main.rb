# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'json'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require MAIN_RB

# The `os` gem is optional in main.rb (guarded require). Provide a stub so
# install_aws_cli can be exercised without the gem installed.
unless defined?(OS)
  module OS
    def self.mac?
      RUBY_PLATFORM.include?('darwin')
    end
  end
end

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end


# ─── Helpers ──────────────────────────────────────────────────────────────────

# Every variable main.rb reads. Passed as nil to the child process so the
# ambient environment can't leak into ENV validation tests.
MAIN_ENV_KEYS = %w[
  AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION
  AWS_PROJECT_ARN AWS_DEVICE_POOL_ARN AC_BUILD_NUMBER
  AWS_SCHEDULE_RUN_NAME_PREFIX AWS_SCHEDULE_TEST_TYPE
  AWS_UPLOAD_TIMEOUT AWS_TEST_TIMEOUT
  AWS_APP_ARN AWS_APP_UPLOAD_FILE_NAME AWS_APP_UPLOAD_TYPE AWS_APP_UPLOAD_FILE_PATH
  AWS_TEST_ARN AWS_TEST_UPLOAD_FILE_NAME AWS_TEST_UPLOAD_TYPE AWS_TEST_UPLOAD_FILE_PATH
  AWS_TEST_SPEC_ARN AWS_TEST_SPEC_UPLOAD_FILE_NAME AWS_TEST_SPEC_UPLOAD_TYPE AWS_TEST_SPEC_UPLOAD_FILE_PATH
  AC_ENV_FILE_PATH
].freeze

# Run main.rb in a subprocess with given ENV hash.
# Unset keys by passing nil as value.
def run_main(env = {})
  clean_env = MAIN_ENV_KEYS.to_h { |k| [k, nil] }.merge(env)
  # Keep nil values: Open3.capture3 treats a nil value as "unset this variable
  # in the child", which is what isolates the missing-variable tests from the
  # ambient environment.
  Open3.capture3(clean_env, "ruby #{MAIN_RB}")
end

# Set $? to a real Process::Status with the given exit code, without running
# any toolchain binary.
def set_last_status(code)
  Process.wait(Process.spawn(RbConfig.ruby, '-e', "exit #{code}"))
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
    ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'hello'
    expect(get_env_variable('_TEST_VAR')).to eq('hello')
  end

  it 'returns nil when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'returns nil when the value is an empty string' do
    ENV['_TEST_VAR'] = ''
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#run_command' do
  before { allow($stdout).to receive(:puts) }

  it 'prints the command and returns its output on success' do
    expect($stdout).to receive(:puts).with('@@[command] echo hi')
    expect(run_command('echo hi')).to eq("hi\n")
  end

  it 'returns an empty string when the command prints nothing' do
    expect(run_command('true')).to eq('')
  end

  it 'exits with the command exit status when the command fails' do
    expect { run_command('exit 3') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(3) }
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#install_aws_cli' do
  let(:commands) { [] }

  before do
    allow(self).to receive(:run_command) { |cmd| commands << cmd; '' }
  end

  def stub_aws_version(installed)
    allow(self).to receive(:system).with('aws --version') { set_last_status(installed ? 0 : 1) }
  end

  it 'does nothing when aws cli is already installed' do
    stub_aws_version(true)
    install_aws_cli
    expect(commands).to be_empty
  end

  it 'downloads and installs the pkg on macOS' do
    stub_aws_version(false)
    allow(OS).to receive(:mac?).and_return(true)
    install_aws_cli
    expect(commands).to eq([
      "curl #{AWS_DOWNLOAD_URL_FOR_MACOS} -o \"AWSCLIV2.pkg\"",
      'sudo installer -pkg AWSCLIV2.pkg -target /'
    ])
  end

  it 'downloads and installs the zip on Linux' do
    stub_aws_version(false)
    allow(OS).to receive(:mac?).and_return(false)
    install_aws_cli
    expect(commands).to eq([
      "curl #{AWS_DOWNLOAD_URL_FOR_LINUX} -o \"awscliv2.zip\"",
      'unzip awscliv2.zip && ./aws/install'
    ])
  end

  it 'exits when the install command fails' do
    stub_aws_version(false)
    allow(OS).to receive(:mac?).and_return(false)
    allow(self).to receive(:run_command).and_raise(SystemExit.new(1))
    expect { install_aws_cli }.to raise_error(SystemExit)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#create_upload' do
  let(:commands) { [] }
  let(:response) do
    { 'upload' => { 'url' => 'https://s3.example/upload?sig=1', 'arn' => 'arn:aws:devicefarm:upload/1' } }.to_json
  end

  before do
    allow(self).to receive(:run_command) do |cmd|
      commands << cmd
      cmd.start_with?('aws devicefarm create-upload') ? response : ''
    end
  end

  it 'creates the upload, sends the file and returns the upload arn' do
    arn = create_upload('arn:project', 'app.apk', 'ANDROID_APP', '/path/app.apk')
    expect(arn).to eq('arn:aws:devicefarm:upload/1')
    expect(commands).to eq([
      'aws devicefarm create-upload --project-arn "arn:project" --name "app.apk" --type ANDROID_APP',
      'curl -T "/path/app.apk" "https://s3.example/upload?sig=1"'
    ])
  end

  it 'composes the command with empty values when inputs are nil' do
    create_upload(nil, nil, nil, nil)
    expect(commands.first).to eq('aws devicefarm create-upload --project-arn "" --name "" --type ')
    expect(commands.last).to eq('curl -T "" "https://s3.example/upload?sig=1"')
  end

  it "raises with context when the response has no 'upload' field" do
    allow(self).to receive(:run_command).and_return('{}')
    expect { create_upload('arn:project', 'app.apk', 'ANDROID_APP', '/path/app.apk') }
      .to raise_error(RuntimeError, /create-upload response has no 'upload' field/)
  end

  it 'raises when the aws cli returns empty output' do
    allow(self).to receive(:run_command).and_return('')
    expect { create_upload('arn:project', 'app.apk', 'ANDROID_APP', '/path/app.apk') }
      .to raise_error(JSON::ParserError)
  end

  it 'exits when the aws cli command fails' do
    allow(self).to receive(:run_command).and_raise(SystemExit.new(255))
    expect { create_upload('arn:project', 'app.apk', 'ANDROID_APP', '/path/app.apk') }
      .to raise_error(SystemExit) { |e| expect(e.status).to eq(255) }
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_upload' do
  let(:commands) { [] }

  before do
    allow($stdout).to receive(:puts)
    allow(self).to receive(:sleep)
  end

  def stub_statuses(*statuses)
    queue = statuses.dup
    allow(self).to receive(:run_command) do |cmd|
      commands << cmd
      { 'upload' => { 'status' => queue.shift } }.to_json
    end
  end

  it 'returns true when the upload succeeded' do
    stub_statuses('SUCCEEDED')
    expect(check_upload('arn:upload', 5)).to be(true)
    expect(commands).to eq(['aws devicefarm get-upload --arn "arn:upload"'])
  end

  it 'polls until the upload succeeds' do
    stub_statuses('INITIALIZED', 'PROCESSING', 'SUCCEEDED')
    expect(check_upload('arn:upload', 5)).to be(true)
    expect(commands.size).to eq(3)
    expect(self).to have_received(:sleep).with(1).twice
  end

  it 'exits 1 when the upload failed' do
    stub_statuses('FAILED')
    expect($stdout).to receive(:puts).with('Error: App upload failed.')
    expect { check_upload('arn:upload', 5) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
  end

  it 'exits 1 when the timeout is reached' do
    stub_statuses('PROCESSING', 'PROCESSING')
    expect($stdout).to receive(:puts).with('Error: App upload timed out.')
    expect { check_upload('arn:upload', 2) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(commands.size).to eq(2)
  end

  it 'exits 1 without calling aws when the timeout is zero' do
    stub_statuses
    expect { check_upload('arn:upload', 0) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(commands).to be_empty
  end

  it "raises with context when the response has no 'upload' field" do
    allow(self).to receive(:run_command).and_return('{}')
    expect { check_upload('arn:upload', 5) }
      .to raise_error(RuntimeError, /get-upload response has no 'upload' field for arn:upload/)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#check_test' do
  let(:commands) { [] }

  before do
    allow($stdout).to receive(:puts)
    allow(self).to receive(:sleep)
    $farm_result = ''
    $devicepool_arn = ''
    $appupload_arn = ''
  end

  def stub_runs(*runs)
    queue = runs.dup
    allow(self).to receive(:run_command) do |cmd|
      commands << cmd
      { 'run' => queue.shift }.to_json
    end
  end

  let(:completed) do
    { 'status' => 'COMPLETED', 'result' => 'PASSED',
      'devicePoolArn' => 'arn:pool', 'appUpload' => 'arn:app' }
  end

  it 'returns true and stores the run results when completed' do
    stub_runs(completed)
    expect(check_test('arn:run', 60)).to be(true)
    expect(commands).to eq(['aws devicefarm get-run --arn "arn:run"'])
    expect($farm_result).to eq('PASSED')
    expect($devicepool_arn).to eq('arn:pool')
    expect($appupload_arn).to eq('arn:app')
  end

  it 'polls every 10 seconds until the run completes' do
    stub_runs({ 'status' => 'RUNNING' }, { 'status' => 'RUNNING' }, completed)
    expect(check_test('arn:run', 60)).to be(true)
    expect(commands.size).to eq(3)
    expect(self).to have_received(:sleep).with(10).twice
  end

  it 'stores a FAILED result as is' do
    stub_runs(completed.merge('result' => 'FAILED'))
    check_test('arn:run', 60)
    expect($farm_result).to eq('FAILED')
  end

  it 'exits 0 with a warning when the timeout is reached' do
    stub_runs({ 'status' => 'RUNNING' }, { 'status' => 'RUNNING' })
    expect($stdout).to receive(:puts).with('Warning: Maximum waiting time for test results exceeded.')
    expect { check_test('arn:run', 20) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(0) }
    expect(commands.size).to eq(2)
  end

  it 'exits 0 without calling aws when the timeout is zero' do
    stub_runs
    expect { check_test('arn:run', 0) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(0) }
    expect(commands).to be_empty
  end

  it "raises with context when the response has no 'run' field" do
    allow(self).to receive(:run_command).and_return('{}')
    expect { check_test('arn:run', 60) }
      .to raise_error(RuntimeError, /get-run response has no 'run' field for arn:run/)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'ENV validation' do
  # Valid up to (but not including) AC_ENV_FILE_PATH, so no case below ever
  # gets past validation into install_aws_cli / the aws toolchain.
  let(:base_env) do
    {
      'AWS_ACCESS_KEY_ID'            => 'key',
      'AWS_SECRET_ACCESS_KEY'        => 'secret',
      'AWS_DEFAULT_REGION'           => 'eu-west-1',
      'AWS_PROJECT_ARN'              => 'arn:project',
      'AWS_DEVICE_POOL_ARN'          => 'arn:pool',
      'AWS_SCHEDULE_RUN_NAME_PREFIX' => 'run',
      'AWS_SCHEDULE_TEST_TYPE'       => 'APPIUM_NODE',
      'AWS_UPLOAD_TIMEOUT'           => '60',
      'AWS_TEST_TIMEOUT'             => '600',
      'AWS_APP_ARN'                  => 'arn:app',
      'AWS_TEST_ARN'                 => 'arn:test'
    }
  end

  let(:upload_env) do
    base_env.reject { |k, _| %w[AWS_APP_ARN AWS_TEST_ARN].include?(k) }.merge(
      'AWS_APP_UPLOAD_FILE_NAME'  => 'app.apk',
      'AWS_APP_UPLOAD_TYPE'       => 'ANDROID_APP',
      'AWS_APP_UPLOAD_FILE_PATH'  => '/path/app.apk',
      'AWS_TEST_UPLOAD_FILE_NAME' => 'tests.zip',
      'AWS_TEST_UPLOAD_TYPE'      => 'APPIUM_NODE_TEST_PACKAGE',
      'AWS_TEST_UPLOAD_FILE_PATH' => '/path/tests.zip'
    )
  end

  def expect_failure(env, message)
    _out, err, status = run_main(env)
    expect(status.exitstatus).not_to eq(0)
    expect(err).to include(message)
  end

  context 'AC_ENV_FILE_PATH' do
    it 'fails when missing' do
      expect_failure(base_env, 'Missing AC_ENV_FILE_PATH.')
    end

    it 'fails when empty' do
      expect_failure(base_env.merge('AC_ENV_FILE_PATH' => ''), 'Missing AC_ENV_FILE_PATH.')
    end
  end

  # AWS_DEFAULT_REGION is optional in component.yaml (default us-west-2): a
  # missing or empty value must fall back, not abort. Validation proceeds to
  # the next check (AC_ENV_FILE_PATH, intentionally unset here).
  context 'AWS_DEFAULT_REGION' do
    it 'falls back to the default when missing' do
      env = base_env.merge('AWS_DEFAULT_REGION' => nil)
      expect_failure(env, 'Missing AC_ENV_FILE_PATH.')
      expect(run_main(env)[1]).not_to match(/region/i)
    end

    it 'falls back to the default when empty' do
      env = base_env.merge('AWS_DEFAULT_REGION' => '')
      expect_failure(env, 'Missing AC_ENV_FILE_PATH.')
      expect(run_main(env)[1]).not_to match(/region/i)
    end
  end

  {
    'AWS_ACCESS_KEY_ID'            => 'Missing aws access key id.',
    'AWS_SECRET_ACCESS_KEY'        => 'Missing aws secret key.',
    'AWS_PROJECT_ARN'              => 'Missing aws project arn.',
    'AWS_DEVICE_POOL_ARN'          => 'Missing aws device pool arn.',
    'AWS_SCHEDULE_RUN_NAME_PREFIX' => 'Missing aws schedule run name prefix.',
    'AWS_SCHEDULE_TEST_TYPE'       => 'Missing aws schedule test type.'
  }.each do |key, message|
    context key do
      it('fails when missing') { expect_failure(base_env.merge(key => nil), message) }
      it('fails when empty')   { expect_failure(base_env.merge(key => ''), message) }
    end
  end

  context 'when AWS_APP_ARN / AWS_TEST_ARN are not set' do
    {
      'AWS_APP_UPLOAD_FILE_NAME'  => 'Missing aws app upload file name.',
      'AWS_APP_UPLOAD_TYPE'       => 'Missing aws app upload type.',
      'AWS_APP_UPLOAD_FILE_PATH'  => 'Missing aws app upload file path.',
      'AWS_TEST_UPLOAD_FILE_NAME' => 'Missing aws test upload file name.',
      'AWS_TEST_UPLOAD_TYPE'      => 'Missing aws test upload type.',
      'AWS_TEST_UPLOAD_FILE_PATH' => 'Missing aws test upload file path.'
    }.each do |key, message|
      context key do
        it('fails when missing') { expect_failure(upload_env.merge(key => nil), message) }
        it('fails when empty')   { expect_failure(upload_env.merge(key => ''), message) }
      end
    end
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
