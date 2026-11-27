# frozen_string_literal: true

# The order a tree loads its files in does not change the crate: the same tree compiled with the autoloaded files shuffled
# (the reader's `autoload_order:` seam) emits the same files as the default order.
#
#   ruby -Ilib test/test_order_invariance.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestOrderInvariance < Minitest::Test
  SEEDS = [1, 2, 3, 7].freeze

  TREE = {
    "config/application.rbst" => <<~RB,
      server "inv", version: "0.1.0"
      database :sqlite, path: "inv.sqlite3"
    RB
    "app/models/alpha.rbst" => "model do\n  include :Stamps\n  query :alpha, args: {}, returns: :i64, sql: \"SELECT 11\"\nend\n",
    "app/models/beta.rbst" => "model do\n  query :beta, args: {}, returns: :i64, sql: \"SELECT 22\"\nend\n",
    "app/models/gamma.rbst" => "model do\n  query :gamma, args: {}, returns: :i64, sql: \"SELECT 33\"\nend\n",
    "app/models/concerns/stamps.rbst" => "concern :Stamps do\n  expr :now, type: :string, sql: \"datetime('now')\"\nend\n",
    "app/controllers/application_controller.rbst" => "application_controller do\n  before_action :root_guard do\n    \"continue\"\n  end\n  include :Auth\n  before_action :app_guard do\n    \"continue\"\n  end\nend\n",
    "app/controllers/alphas.rbst" => "controller do\n  get \"/alphas\", action: :index do\n    \"\#{alpha}\"\n  end\nend\n",
    "app/controllers/betas.rbst" => "controller do\n  get \"/betas\", action: :index do\n    \"\#{beta}\"\n  end\nend\n",
    "app/controllers/admin/gammas.rbst" => "controller do\n  get \"/gammas\", action: :index do\n    \"\#{gamma}\"\n  end\nend\n",
    "app/controllers/concerns/auth.rbst" => "concern :Auth do\n  before_action :auth_guard do\n    \"continue\"\n  end\nend\n",
    "config/routes.rbst" => "fragment do\n  get \"/from-routes\" do\n    \"r\"\n  end\nend\n"
  }.freeze

  def emit_all(file, order = nil) = AxumDsl::Emit.files(AxumDsl.read(file, autoload_order: order), file)

  def test_a_shuffled_load_order_emits_the_same_crate
    Dir.mktmpdir("order") do |dir|
      TREE.each do |rel, text|
        FileUtils.mkdir_p(File.join(dir, File.dirname(rel)))
        File.write(File.join(dir, rel), text)
      end
      file = File.join(dir, "config", "application.rbst")
      base = emit_all(file)
      assert_includes base["src/main.rs"], "SELECT 33"
      SEEDS.each do |seed|
        shuffled = emit_all(file, ->(files) { files.shuffle(random: Random.new(seed)) })
        assert_equal base.keys.sort, shuffled.keys.sort, "seed #{seed}"
        base.each { |name, text| assert_equal text, shuffled[name], "#{name} differs for seed #{seed}" }
      end
    end
  end
end
