# frozen_string_literal: true

require "json"
require "net/http"

module Reanimator
  # What a project's users really get: the newest version on its language's
  # registry. A name alone proves nothing (`dog` on crates.io is not the DNS
  # client), so the package must name the repository as its own.
  class PublishedPackage
    # How each registry is asked, and where it holds the answer.
    REGISTRIES = {
      ruby: {url: "https://rubygems.org/api/v1/gems/%s.json", read: lambda { |data|
        [data["version"], data["version_created_at"], [data["source_code_uri"], data["homepage_uri"]]]
      }},
      rust: {url: "https://crates.io/api/v1/crates/%s", read: lambda { |data|
        crate = data.fetch("crate")
        [crate["max_version"], crate["updated_at"], [crate["repository"], crate["homepage"]]]
      }},
      node: {url: "https://registry.npmjs.org/%s", read: lambda { |data|
        latest = data.dig("dist-tags", "latest")
        [latest, data.dig("time", latest.to_s), [data.dig("repository", "url"), data["homepage"]]]
      }}
    }.freeze
    # An address of a repository on github.com itself, in the forms manifests use.
    ADDRESS = %r{\A(?:git\+)?(?:(?:https?|git|ssh)://(?:git@|www\.)?github\.com/|git@github\.com:|github:)([\w-]+/[\w.-]+)}
    BYTES = 30_000_000
    PACKAGE_NAME = %r{\A(?:@[\w.-]+/)?[\w.-]+\z}

    # The registry did not answer, which says nothing of the package.
    class Unreachable < Error; end

    attr_reader :registry, :version, :published_at

    def initialize(registry:, version:, published_at:)
      @registry = registry
      @version = version
      @published_at = published_at
      freeze
    end

    # @param same [#call] whether an owner/repo is this repository, by any
    #   name it has had
    # @return [PublishedPackage, nil] nil where there is none, or none that
    #   says it comes from this repository
    def self.of(ecosystem, name, same:, get: method(:get))
      return unless name&.match?(PACKAGE_NAME)

      source = REGISTRIES.fetch(ecosystem.key)
      data = get.call(format(source[:url], name.sub("/", "%2F"))) or return
      version, date, addresses = source[:read].call(data)
      return unless version && date && addresses.compact.any? { |address| (named = address.to_s[ADDRESS, 1]) && same.call(named.delete_suffix(".git")) }

      new(registry: ecosystem.registry, version: version, published_at: Time.iso8601(date))
    rescue KeyError, TypeError, ArgumentError, NoMethodError
      nil # an answer in a shape no registry gives
    end

    def self.get(url)
      uri = URI(url)
      body = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
        http.request_get(uri.request_uri, "User-Agent" => "reanimator") { |answer| break bounded(answer) }
      end
      JSON.parse(body) if body
    rescue SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, IOError, Zlib::Error, Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, URI::Error, JSON::ParserError
      raise Unreachable, "#{url} did not answer"
    end

    # @return [String, nil] what was answered, or nil where there is no such package
    def self.bounded(answer)
      return if answer.is_a?(Net::HTTPNotFound)
      raise Unreachable, "the registry answered #{answer.code}" unless answer.is_a?(Net::HTTPOK)

      body = +""
      answer.read_body { |part| (body.bytesize > BYTES) ? break : body << part }
      (body.bytesize <= BYTES) ? body : raise(Unreachable, "the registry answered with too much")
    end
    private_class_method :bounded
  end
end
