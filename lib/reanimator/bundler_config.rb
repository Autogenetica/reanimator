# frozen_string_literal: true

module Reanimator
  # A Bundler config file with its credentials left out (ADR-010).
  #
  # One file holds both what a check needs and what it must never see:
  # `bundle config set --local path /bundle` and `bundle config set
  # github.com user:token` land side by side, as BUNDLE_PATH and
  # BUNDLE_GITHUB__COM. Bundler reads a credential from any key named after a
  # host or source URL, and also keeps mirror URLs and client certificates
  # here, so no list of credential names could be complete. Only settings
  # known to choose where gems are, which load and how Bundler behaves are
  # kept, the way {CheckEnvironment} passes only named variables; a key
  # Bundler adds later is dropped until it is listed.
  #
  # Bundler writes one `KEY: "value"` per line. Any other line - a list item,
  # a value continued on the next line, a key Bundler would not write - is
  # dropped, rather than guessed at.
  module BundlerConfig
    # Bundler's names for these, as its config file spells them (a dot in
    # the setting is `__`): path, path.system, bin, without, with, only, ...
    KEPT = %w[
      PATH PATH__SYSTEM BIN WITHOUT WITH ONLY FROZEN DEPLOYMENT JOBS RETRY TIMEOUT REDIRECT
      DISABLE_SHARED_GEMS CACHE_ALL CACHE_ALL_PLATFORMS CACHE_PATH FORCE_RUBY_PLATFORM AUTO_CLEAN_WITHOUT_PATH
      CLEAN NO_INSTALL NO_PRUNE ALLOW_OFFLINE_INSTALL PREFER_PATCH DEFAULT_INSTALL_USES_PATH PATH_RELATIVE_TO_CWD
      DISABLE_EXEC_LOAD DISABLE_VERSION_CHECK SILENCE_ROOT_WARNING SILENCE_DEPRECATIONS IGNORE_MESSAGES
      LOCKFILE_CHECKSUMS GLOBAL_GEM_CACHE SETUP_MAKES_KERNEL_GEM_PUBLIC
    ].map { |name| "BUNDLE_#{name}" }.freeze

    SETTING = /\A(BUNDLE_[A-Z0-9_]+):[ \t]+\S/

    # text    - the file as a check may see it
    # dropped - how many lines were left out
    Filtered = Struct.new(:text, :dropped)

    module_function

    # @param text [String] a Bundler config file's contents
    # @return [Filtered]
    def filter(text)
      lines = text.dup.force_encoding(Encoding::UTF_8).scrub("").lines.map(&:chomp)
      kept = lines.select { |line| line == "---" || KEPT.include?(line[SETTING, 1]) }
      dropped = lines.count { |line| !line.strip.empty? } - kept.size
      Filtered.new(kept.map { |line| "#{line}\n" }.join, dropped)
    end

    # Every Bundler config file under a directory: each `.bundle/config`
    # beside a Gemfile, at the top or below it. Links are not followed.
    # @return [Array<String>] absolute paths
    def under(root)
      Dir.glob("**/.bundle/config", base: root).map { |relative| File.join(root, relative) }
        .select { |path| File.file?(path) && !File.symlink?(path) }
    end
  end
end
