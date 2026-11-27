# frozen_string_literal: true

module R2rCore
  # Where each dialect's files live in a Rails-shaped tree. Plain data and small pure functions: no file is read.
  #
  # A dialect's root is `config/application.rbst`, and the paths it writes resolve against the app root, the folder
  # above `config/`, as `Rails.root` does. A legacy root (`NAME.axum.rb`, beside its `models/`, `views/` ...) is its
  # own app root, and its folders carry no `app/` prefix.
  module Layout
    # `root_file`: the root of a tree, relative to the app root. `suffixes`: what a DSL file may end in, longest
    # first. `folders`: role => path in a tree. `legacy_folders`: role => path beside a legacy root (a role with no
    # entry has no legacy place).
    Dialect = Struct.new(:root_file, :suffixes, :folders, :legacy_folders, keyword_init: true)

    AXUM = Dialect.new(
      root_file: "config/application.rbst",
      suffixes: %w[.axum.rb .rbst].freeze,
      folders: {
        models: "app/models", model_concerns: "app/models/concerns",
        controllers: "app/controllers", controller_concerns: "app/controllers/concerns",
        views: "app/views", routes: "config/routes.rbst", schema: "db/schema.rbst", laws: "test/laws"
      }.freeze,
      legacy_folders: { models: "models", model_concerns: "models/concerns", controllers: "controllers",
                        controller_concerns: "controllers/concerns", views: "views" }.freeze
    ).freeze

    TABLE = { axum: AXUM }.freeze

    module_function

    # True when `root_path` is the root file of a tree.
    def tree_root?(dialect, root_path) = File.expand_path(root_path).end_with?("/#{dialect.root_file}")

    # The folder the paths a root writes resolve against.
    def app_root(dialect, root_path)
      full = File.expand_path(root_path)
      tree_root?(dialect, full) ? full.delete_suffix("/#{dialect.root_file}") : File.dirname(full)
    end

    # The folder of `role` relative to the app root, or nil when this kind of root has none.
    def folder(dialect, root_path, role)
      (tree_root?(dialect, root_path) ? dialect.folders : dialect.legacy_folders)[role]
    end

    # The suffix a DSL file name ends in, or nil when it is not a DSL file.
    def suffix(dialect, name) = dialect.suffixes.find { |s| name.end_with?(s) }

    # `rel` without its DSL suffix.
    def strip_suffix(dialect, rel)
      s = suffix(dialect, rel)
      s ? rel.delete_suffix(s) : rel
    end

    # The paths that differ from `path` only in the suffix: the files a second file of the same name would shadow.
    def twins(dialect, path)
      s = suffix(dialect, path)
      return [] unless s

      stem = path.delete_suffix(s)
      (dialect.suffixes - [s]).map { |o| stem + o }
    end
  end
end
