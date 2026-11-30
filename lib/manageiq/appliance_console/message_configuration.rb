require 'active_support/core_ext/module/delegation'
require 'pathname'

require_relative './manageiq_user_mixin'

module ManageIQ
  module ApplianceConsole
    class MessageConfiguration
      include ManageIQ::ApplianceConsole::ManageiqUserMixin
      include ManageIQ::ApplianceConsole::Prompts

      attr_reader :message_keystore_username, :message_keystore_password,
                  :message_server_host, :message_server_port,
                  :miq_config_dir_path, :config_dir_path, :sample_config_dir_path,
                  :client_properties_path, :kafka_security_path,
                  :keystore_dir_path, :truststore_path, :keystore_path,
                  :messaging_yaml_sample_path, :messaging_yaml_path,
                  :ca_cert_path

      BASE_DIR                          = "/var/lib/kafka".freeze
      BIN_DIR                           = "/opt/kafka/bin".freeze
      LOGS_DIR                          = "#{BASE_DIR}/logs".freeze
      CONFIG_DIR                        = "/etc/kafka/config".freeze
      SAMPLE_CONFIG_DIR                 = "/etc/kafka/config-sample".freeze
      MIQ_CONFIG_DIR                    = ManageIQ::ApplianceConsole::RAILS_ROOT.join("config").freeze
      FIPS_PROVIDERS                    = %w[SunSASL JdkSASL SunJGSS].freeze

      def self.available?
        File.exist?("#{BIN_DIR}/kafka-run-class.sh")
      end

      def self.configured?
        MessageServerConfiguration.configured? || MessageClientConfiguration.configured?
      end

      def initialize(options = {})
        @message_server_port        = options[:message_server_port] || 9093
        @message_keystore_username  = options[:message_keystore_username] || "admin"
        @message_keystore_password  = options[:message_keystore_password]

        @miq_config_dir_path        = Pathname.new(MIQ_CONFIG_DIR)
        @config_dir_path            = Pathname.new(CONFIG_DIR)
        @sample_config_dir_path     = Pathname.new(SAMPLE_CONFIG_DIR)

        @client_properties_path     = config_dir_path.join("client.properties")
        @kafka_security_path        = config_dir_path.join("kafka.security")
        @keystore_dir_path          = config_dir_path.join("keystore")
        @truststore_path            = keystore_dir_path.join("truststore.p12")
        @keystore_path              = keystore_dir_path.join("keystore.p12")

        @messaging_yaml_sample_path = miq_config_dir_path.join("messaging.kafka.yml")
        @messaging_yaml_path        = miq_config_dir_path.join("messaging.yml")
        @ca_cert_path               = keystore_dir_path.join("ca-cert")
      end

      def already_configured?
        installed_file_found = false
        installed_files.each do |f|
          if File.exist?(f)
            installed_file_found = true
            say("Installed file #{f} found.")
          end
        end
        installed_file_found
      end

      def ask_questions
        return false unless valid_environment?

        ask_for_parameters
        show_parameters
        return false unless agree("\nProceed? (Y/N): ")

        return false unless host_resolvable?(message_server_host) && host_reachable?(message_server_host, "Message Server Host:")

        true
      end

      def create_client_properties
        say(__method__.to_s.tr("_", " ").titleize)

        return if file_found?(client_properties_path)

        algorithm = message_server_host.ipaddress? ? "" : "HTTPS"
        protocol = secure? ? "SASL_SSL" : "PLAINTEXT"
        content = secure? ? secure_client_properties_content(algorithm, protocol) : unsecure_client_properties_content(algorithm, protocol)

        File.write(client_properties_path, content)
      end

      # Writes the kafka.security file, which is passed to the JVM with
      # -Djava.security.properties, adding any of the FIPS_PROVIDERS that are
      # not already registered as a fips.provider.N in the JDK's java.security.
      # New providers are numbered after the highest existing fips.provider.N.
      def create_kafka_security
        say(__method__.to_s.tr("_", " ").titleize)

        return if file_found?(kafka_security_path)

        security_file = java_security_path
        if security_file.nil?
          say("\tWARNING: Unable to locate the JDK java.security file. Taking no action.")
          return
        end

        content = kafka_security_content(security_file)
        if content.empty?
          say("\tFIPS providers #{FIPS_PROVIDERS.join(", ")} are already present in #{security_file}. Taking no action.")
          return
        end

        File.write(kafka_security_path, content)
      end

      def kafka_security_content(security_file)
        existing    = fips_providers(security_file)
        next_number = (existing.keys.max || 0) + 1

        missing = FIPS_PROVIDERS - existing.values
        missing.each_with_index.map { |provider, i| "fips.provider.#{next_number + i}=#{provider}\n" }.join
      end

      # Returns a Hash of fips.provider number => provider name from the java.security file
      def fips_providers(security_file)
        File.foreach(security_file).each_with_object({}) do |line, providers|
          next unless (match = line.match(/^\s*fips\.provider\.(\d+)\s*=\s*(\S+)/))

          providers[match[1].to_i] = match[2]
        end
      end

      def java_security_path
        java_homes = [ENV.fetch("JAVA_HOME", nil), java_home_from_path].compact.reject(&:empty?)
        java_homes.map { |home| File.join(home, "conf", "security", "java.security") }.detect { |path| File.exist?(path) }
      end

      def java_home_from_path
        java = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "java") }.detect { |path| File.executable?(path) }
        File.expand_path("../..", File.realpath(java)) if java
      end

      def secure_client_properties_content(algorithm, protocol)
        secure_content = <<~CLIENT_PROPERTIES
          ssl.truststore.location=#{truststore_path}
          ssl.truststore.password=#{properties_escape(message_keystore_password)}
          ssl.truststore.type=PKCS12
          ssl.enabled.protocols=TLSv1.2,TLSv1.3
        CLIENT_PROPERTIES

        unsecure_client_properties_content(algorithm, protocol) + secure_content
      end

      def unsecure_client_properties_content(algorithm, protocol)
        <<~CLIENT_PROPERTIES
          ssl.endpoint.identification.algorithm=#{algorithm}

          sasl.mechanism=PLAIN
          security.protocol=#{protocol}
          sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required \\
            username=#{message_keystore_username} \\
            password=#{properties_escape(jaas_quote(message_keystore_password))} ;
        CLIENT_PROPERTIES
      end

      # Quote a value for a JAAS config entry, escaping backslashes and double quotes.
      def jaas_quote(value)
        %("#{value.to_s.gsub(/["\\]/) { |c| "\\#{c}" }}")
      end

      # Escape a value for a Java .properties file, where backslash is an escape character.
      def properties_escape(value)
        value.gsub("\\") { "\\\\" }
      end

      def configure_messaging_yaml
        say(__method__.to_s.tr("_", " ").titleize)

        return if file_found?(messaging_yaml_path)

        data = File.read(messaging_yaml_sample_path)
        messaging_yaml =
          if YAML.respond_to?(:safe_load)
            YAML.safe_load(data, :aliases => true)
          else
            YAML.load(data) # rubocop:disable Security/YAMLLoad
          end

        messaging_yaml["production"]["host"]      = message_server_host
        messaging_yaml["production"]["port"]      = message_server_port
        messaging_yaml["production"]["username"]  = message_keystore_username
        messaging_yaml["production"]["password"]  = ManageIQ::Password.try_encrypt(message_keystore_password)

        if secure?
          messaging_yaml["production"]["ssl"]     = true
          messaging_yaml["production"]["ca_file"] = ca_cert_path.to_path
        else
          messaging_yaml["production"]["ssl"] = false
        end

        File.open(messaging_yaml_path, "w") do |f|
          f.write(messaging_yaml.to_yaml)
          f.chown(manageiq_uid, manageiq_gid)
        end
      end

      def remove_installed_files
        say(__method__.to_s.tr("_", " ").titleize)

        installed_files.each do |f|
          if File.symlink?(f)
            # Remove the target of a symlink (e.g. messaging.yml) rather than the link itself,
            # so that the link is preserved and later writes go through it to the target.
            # A dangling symlink has nothing to remove and is left in place.
            FileUtils.rm_rf(File.realpath(f)) if File.exist?(f)
          else
            FileUtils.rm_rf(f)
          end
        end
      end

      def valid_environment?
        if already_configured?
          unconfigure if agree("\nAlready configured on this Appliance, Un-Configure first? (Y/N): ")
          return false unless agree("\nProceed with Configuration? (Y/N): ")
        end
        true
      end

      def file_found?(path)
        return false unless File.exist?(path)

        say("\tWARNING: #{path} already exists. Taking no action.")
        true
      end

      def files_found?(path_list)
        return false unless path_list.all? { |path| File.exist?(path) }

        path_list.each { |path| file_found?(path) }
        true
      end

      def file_contains?(path, content)
        return false unless File.exist?(path)

        content.split("\n").each do |l|
          l.gsub!("/", "\\/")
          l.gsub!(/password=.*$/, "password=") # Remove the password as it can have special characters that grep can not match.
          return false unless File.foreach(path).grep(/#{l}/).any?
        end

        say("Content already exists in #{path}. Taking no action.")
        true
      end

      def host_reachable?(host, what)
        require 'net/ping'
        say("Checking connectivity to #{host} ... ")
        unless Net::Ping::External.new(host).ping
          say("Failed.\nCould not connect to #{host},")
          say("the #{what} must be reachable by name.")
          return false
        end
        say("Succeeded.")
        true
      end

      def host_resolvable?(host)
        require 'ipaddr'
        require 'resolv'

        say("Checking if #{host} is resolvable ... ")
        begin
          Resolv.getaddress(host)
        rescue Resolv::ResolvError => e
          say("Failed.\nHostname #{host} is not resolvable: #{e.message}")

          return false
        end

        say("Succeeded.")
        true
      end

      def unconfigure
        remove_installed_files
      end

      def secure?
        message_server_port == 9_093
      end
    end
  end
end
