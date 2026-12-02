# frozen_string_literal: true

require "prism"
require "digest"
require_relative "axum_dsl/version"
require "json"
# The sibling r2r-core checkout (the Gemfile's path entry) wins over an installed gem, so a change to it is seen
# without a reinstall; an installed dialect gem has no sibling and loads the installed r2r-core.
r2r_core_sibling = File.expand_path("../../r2r-core/lib", __dir__)
$LOAD_PATH.unshift(r2r_core_sibling) if File.directory?(r2r_core_sibling)
require "r2r_core"

module AxumDsl
  # The kernel's error (message, suggestions, diagnostics) and its Diag; only the path to show is ours.
  CompileError = R2rCore::CompileError

  module Diag
    include R2rCore::Diag

    def diag_file(node) = AxumDsl.file_of(node) || @path
    def diag_code = "E-WEB"
  end

  # The file each parse came from, for the files `use_dsl` splices in. A Prism node knows its parse's Source
  # object but no path, so the reader registers each parse here ([shown path, absolute path]) and an error or a
  # notice on any node, however late it is raised, names that node's own file. Reset for each compile.
  SOURCE_FILES = {}.compare_by_identity

  def self.register_source(program, shown, real) = SOURCE_FILES[program.location.send(:source)] = [shown, real]
  def self.file_of(node) = SOURCE_FILES[node.location.send(:source)]&.first
  def self.real_file_of(node) = SOURCE_FILES[node.location.send(:source)]&.last

  # A path as the registry and the language server compare it: resolved when it exists, absolute when it does
  # not (an editor buffer not yet saved).
  def self.canon(path) = File.exist?(path) ? File.realpath(path) : File.expand_path(path)

  RUST_ESC = { "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\x00" => "\\0" }.freeze

  # Escape order matters: callers double `{`/`}` AFTER esc, and esc never emits braces.
  def self.esc(str) = str.gsub(/[\\"\n\r\t\x00]/, RUST_ESC)
  def self.rstr(str) = "\"#{esc(str)}\""

  # A Rust char literal for one character (used by tr and delete).
  def self.rchar(chr)
    return "'\\''" if chr == "'"

    chr.ord.between?(0x20, 0x7e) ? "'#{chr}'" : format("'\\u{%x}'", chr.ord)
  end

  # The notes accumulate in the module across compiles; a long-lived process (the language server) compiles
  # many times, so every compile starts from an empty set. `check` and `build` read once and report, so this
  # is invisible to them.
  def self.read(path, types: nil, graph: nil, autoload_order: nil)
    Notify.reset!
    Reader.new(path, types: types, graph: graph, autoload_order: autoload_order).read
  end

  # A short content digest, for a notice that names which bytes of an input a build read: a driver can
  # compare it against a buffer to tell whether the build used stale disk text.
  def self.short_digest(text) = Digest::SHA256.hexdigest(text)[0, 12]
end

module AxumDsl
  # The plain shared modules are aliased; the host-bound ones are installed below, where each is first needed.
  Suggest = R2rCore::Suggest
  RegexTranslate = R2rCore::RegexTranslate
  CompositeTypes = R2rCore::CompositeTypes
end
begin
  require "laws"
rescue LoadError
  # r2r-laws is not installed: use the sibling checkout, as the Gemfile's path entry does.
  $LOAD_PATH.unshift(File.expand_path("../../r2r-laws/lib", __dir__))
  require "laws"
end
require_relative "axum_dsl/schema"
require_relative "axum_dsl/notify"
R2rCore.install(AxumDsl, :bindings)
R2rCore.install(AxumDsl, :type_names, scalars: { time: "Time" }, struct_fields: { "upload" => "Upload" })
require_relative "axum_dsl/type_graph"
R2rCore.install(AxumDsl, :json_literal)
require_relative "axum_dsl/views"
require_relative "axum_dsl/locales"
require_relative "axum_dsl/db"
require_relative "axum_dsl/cookies"
require_relative "axum_dsl/signed_id"
require_relative "axum_dsl/send_file"
require_relative "axum_dsl/force_ssl"
require_relative "axum_dsl/http_parity"
require_relative "axum_dsl/crc32"
require_relative "axum_dsl/url"
require_relative "axum_dsl/multipart"
require_relative "axum_dsl/qr_code"
require_relative "axum_dsl/opengraph"
require_relative "axum_dsl/image_variant"
require_relative "axum_dsl/web_push"
require_relative "axum_dsl/webhook"
require_relative "axum_dsl/sessions"
require_relative "axum_dsl/csrf"
require_relative "axum_dsl/rack_defaults"
require_relative "axum_dsl/method_override"
require_relative "axum_dsl/format_extension"
require_relative "axum_dsl/propshaft"
require_relative "axum_dsl/front"
require_relative "axum_dsl/cable"
require_relative "axum_dsl/jobs"
require_relative "axum_dsl/mailers"
require_relative "axum_dsl/response_cache"
require_relative "axum_dsl/sanitize"
require_relative "axum_dsl/body_surface"
require_relative "axum_dsl/cargo_build"
require_relative "axum_dsl/console_rust"
require_relative "axum_dsl/console"
R2rCore.install(AxumDsl, :lockfile)
require_relative "axum_dsl/manifest"
R2rCore.install(AxumDsl, :rbi)
require_relative "axum_dsl/relation_queries"
require_relative "axum_dsl/decl_dag"
require_relative "axum_dsl/reader"
require_relative "axum_dsl/emit"
require_relative "axum_dsl/emit_workspace"
require_relative "axum_dsl/emit_diff"

# The doc sentences and the generated skill read the compiler's tables (SIG, TYPES, Body::ALLOWED_METHODS,
# Notify::CODES and the shim catalog), so a reference page cannot drift from the compiler.
require_relative "axum_dsl/docs"
require_relative "axum_dsl/skill"
require_relative "axum_dsl/lsp"

require_relative "axum_dsl/openapi"

require_relative "axum_dsl/dev"

require_relative "axum_dsl/generators"
require_relative "axum_dsl/routes_report"
require_relative "axum_dsl/credentials"
require_relative "axum_dsl/test_runner"

# Later waves add their requires here.
