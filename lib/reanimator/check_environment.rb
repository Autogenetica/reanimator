# frozen_string_literal: true

module Reanimator
  # The environment an executed check is given (ADR-010 decision 3): an
  # allowlist, never the invoking process's whole environment. Tokens live in
  # environment variables - REANIMATOR_GITHUB_TOKEN, GITHUB_TOKEN, AWS keys, a
  # Bundler source's credentials - and a check is repository code, so it gets
  # only what running Ruby needs. A contract can drop more names
  # (`security: { secrets: { env: [...] } }`); nothing can add one back.
  #
  # Applied to every executed check, confined or not: it needs no kernel
  # support, so there is no host on which it is best effort.
  module CheckEnvironment
    # PATH finds the toolchain. HOME, USER and LOGNAME say who is running
    # (HOME is masked when confined; tools still expect it set). LANG,
    # LANGUAGE, LC_* and TZ keep output and time handling as the suite
    # expects; TERM and NO_COLOR its formatting. CI is how suites know they run
    # unattended. SSL_CERT_FILE/DIR name a trust store, not a secret.
    #
    # The GEM_*, RUBY_*, RUBYOPT, RUBYLIB and RBENV_* names select the Ruby
    # and gem set chruby, rbenv and the official images arrange. BUNDLE_*
    # names are listed one by one because Bundler also reads credentials from
    # BUNDLE_<HOST> (BUNDLE_GITHUB__COM=user:token); only settings that choose
    # where gems are and which groups load pass. BUNDLE_GEMFILE does not: it
    # would point a check at the original checkout's Gemfile instead of its
    # own copy.
    #
    # Deliberately absent: TMPDIR (it names a host directory; /tmp is the
    # check's own when confined), proxy settings (they can carry
    # user:password), SSH_AUTH_SOCK and every token.
    NAMES = %w[
      PATH
      HOME
      USER
      LOGNAME
      LANG
      LANGUAGE
      TERM
      TZ
      CI
      NO_COLOR
      SSL_CERT_FILE
      SSL_CERT_DIR
      GEM_HOME
      GEM_PATH
      GEM_ROOT
      RUBY_ROOT
      RUBY_ENGINE
      RUBY_VERSION
      RUBY_PATCHLEVEL
      RUBYOPT
      RUBYLIB
      RUBY_YJIT_ENABLE
      RBENV_ROOT
      RBENV_VERSION
      BUNDLE_PATH
      BUNDLE_APP_CONFIG
      BUNDLE_WITHOUT
      BUNDLE_WITH
      BUNDLE_FROZEN
      BUNDLE_DEPLOYMENT
      BUNDLE_JOBS
      BUNDLE_RETRY
      BUNDLE_SILENCE_ROOT_WARNING
    ].freeze
    # Locale categories, LC_ALL and the rest.
    PREFIXES = %w[LC_].freeze

    module_function

    # @param source [Hash] the environment to filter
    # @param drop [Array<String>] names the contract hides as well
    # @return [Hash{String=>String}]
    def for(source = base, drop: [])
      source.select { |name, _| allowed?(name) && !drop.include?(name) }
    end

    # The entries of a PATH-like variable, split as bytes: one need not be
    # text.
    # @return [Array<String>]
    def entries(value)
      value.to_s.b.split(File::PATH_SEPARATOR).map { |entry| entry.force_encoding(value.encoding) }
    end

    def allowed?(name) = NAMES.include?(name) || PREFIXES.any? { |prefix| name.start_with?(prefix) }

    # The environment Reanimator itself was started with. Under `bundle exec`
    # Bundler has added its own settings (RUBYOPT=-rbundler/setup, a Gemfile
    # path) for Reanimator's bundle; a check runs its repository's bundle.
    def base
      return ENV.to_h unless defined?(Bundler) && Bundler.respond_to?(:original_env)

      Bundler.original_env
    end
  end
end
