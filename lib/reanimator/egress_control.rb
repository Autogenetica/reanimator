# frozen_string_literal: true

module Reanimator
  # Decides how executed checks are held to the security posture's network
  # promise (specification section 12). A posture that denies egress is either
  # *enforced* - every command runs inside an empty network namespace - or the
  # run *refuses* to execute. It never runs unprotected while the posture says
  # otherwise: the same fail-closed rule applied to unreadable snapshots and
  # expired waivers.
  #
  # Enforcement uses an unprivileged Linux user + network namespace
  # (`unshare`), which leaves the command only a loopback interface. On a Mac
  # the only enforcement is the confinement backend's own: Apple `container`
  # gives each check's VM no network (`--network none`), proven by its probe
  # ({ExecutionBoundary.for}, {.denied_by}). `sandbox-exec` is deprecated and
  # is not used, so without that a denying posture refuses rather than
  # pretending.
  #
  # Postures that permit network are not restricted, and the decision says so
  # plainly - the balanced posture's package-registry allowlist is advisory.
  module EgressControl
    # How one run treats the network.
    #
    # mode   - :denied (enforced), :unrestricted, or :refused
    # prefix - argv placed before the command (nil when refused)
    # reason - plain-language statement of what is, or is not, enforced
    Decision = Struct.new(:mode, :prefix, :reason) do
      def denied? = mode == :denied

      def refused? = mode == :refused
    end

    # Unprivileged namespace invocations, most faithful first.
    # `--map-current-user` keeps the caller's uid inside the namespace; older
    # util-linux only offers `--map-root-user`, which still isolates the network.
    NAMESPACE_PREFIXES = [
      %w[--user --map-current-user --net],
      %w[--user --map-root-user --net]
    ].freeze

    # What denied egress holds, and what it does not: a Unix socket on the
    # filesystem is reached through a path, not a network interface, so a
    # listener at /run/*.sock still answers. Confinement masks the system
    # sockets that would be root on the host (Confinement::Linux::SOCKETS);
    # the rest stay, since a check may need one (a test database's).
    DENIED = "network egress denied by an empty network namespace, though Unix sockets on the filesystem other " \
      "than the masked system ones stay reachable"

    # Passes only when the namespace really is empty: the sole interface listed
    # in the process's own /proc/net/dev, after its two header lines, is
    # loopback. Shell builtins only, so no program found through a PATH can
    # answer for it.
    LOOPBACK_ONLY = "(n=0; while IFS= read -r line; do n=$((n + 1)); [ $n -gt 2 ] || continue; " \
      "i=${line%%:*}; [ \"${i##* }\" = lo ] || exit 1; done < /proc/net/dev; [ $n -eq 3 ])"

    module_function

    # @param posture [SecurityPosture]
    # @param namespace [#call] returns an enforcing argv prefix, or nil
    # @return [Decision]
    def for(posture, namespace: method(:namespace_prefix))
      case posture.network
      when :deny
        prefix = namespace.call
        if prefix
          Decision.new(mode: :denied, prefix: prefix, reason: DENIED)
        else
          Decision.new(mode: :refused, prefix: nil, reason: refusal(posture))
        end
      when :package_registries
        unrestricted("network not restricted; the #{posture} posture's package-registry allowlist is advisory")
      else
        unrestricted("network not restricted; the #{posture} posture declares no egress rule")
      end
    end

    # An argv prefix proven to isolate the network on this host, or nil. Probed
    # once per process: namespace support does not change while running.
    def namespace_prefix
      return @namespace_prefix if defined?(@namespace_prefix)

      @namespace_prefix = linux? ? candidates.find { |prefix| isolates?(prefix) } : nil
    end

    # `unshare` and the probe's `sh` come from root-owned system directories
    # ({SystemTools}), never PATH, where a relative entry leads into the
    # repository and its own `bin/unshare` could fake the proof. The probe
    # gets that PATH and nothing else of Reanimator's environment.
    def candidates
      unshare = SystemTools.path("unshare")
      unshare ? NAMESPACE_PREFIXES.map { |args| [unshare, *args] } : []
    end

    def isolates?(prefix)
      sh = SystemTools.path("sh")
      sh && system({"PATH" => SystemTools.search_path}, *prefix, sh, "-c", LOOPBACK_ONLY,
        out: File::NULL, err: File::NULL, unsetenv_others: true) == true
    rescue SystemCallError
      false
    end

    def linux? = RUBY_PLATFORM.include?("linux")

    # Egress denied by a proven confinement backend that denies the network
    # itself, in its own prefix.
    def denied_by(backend)
      reason = backend.respond_to?(:network_denial) ? backend.network_denial : "network egress denied by the confinement"
      Decision.new(mode: :denied, prefix: [], reason: reason)
    end

    def unrestricted(reason) = Decision.new(mode: :unrestricted, prefix: [], reason: reason)

    def refusal(posture)
      why = linux? ? "unprivileged network namespaces are unavailable" : "no network sandbox on #{RUBY_PLATFORM}"
      "the #{posture} posture requires denied network egress and this runner cannot enforce it (#{why})"
    end
  end
end
