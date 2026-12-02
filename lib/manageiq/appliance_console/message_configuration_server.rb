require "awesome_spawn"
require "fileutils"
require "linux_admin"
require "manageiq/appliance_console/message_configuration"

module ManageIQ
  module ApplianceConsole
    class MessageServerConfiguration < MessageConfiguration
      attr_reader :jaas_config_path,
                  :server_properties_path, :server_properties_sample_path,
                  :ca_cert_srl_path, :ca_key_path, :cert_file_path, :cert_signed_path,
                  :keystore_files, :installed_files, :message_persistent_disk

      DATA_DIRECTORY       = Pathname.new("/var/lib/kafka/data").freeze
      PERSISTENT_DIRECTORY = Pathname.new("/var/lib/kafka/persistent_data").freeze
      PERSISTENT_NAME      = "kafka_messages".freeze

      def initialize(options = {})
        super(options)

        @message_server_host           = options[:message_server_host] || my_hostname
        @message_persistent_disk       = LinuxAdmin::Disk.new(:path => options[:message_persistent_disk]) unless options[:message_persistent_disk].nil?

        @jaas_config_path              = config_dir_path.join("kafka_server_jaas.conf")
        @server_properties_path        = config_dir_path.join("server.properties")
        @server_properties_sample_path = sample_config_dir_path.join("server.properties")

        @ca_cert_srl_path              = keystore_dir_path.join("ca-cert.srl")
        @ca_key_path                   = keystore_dir_path.join("ca-key")
        @cert_file_path                = keystore_dir_path.join("cert-file")
        @cert_signed_path              = keystore_dir_path.join("cert-signed")

        @keystore_files  = [ca_cert_path, ca_cert_srl_path, ca_key_path, cert_file_path, cert_signed_path, truststore_path, keystore_path]
        @installed_files = [jaas_config_path, client_properties_path, kafka_security_path, server_properties_path, messaging_yaml_path, LOGS_DIR] + keystore_files
      end

      def configure
        begin
          configure_persistent_disk         # Configure the persistent message store on a different disk
          create_jaas_config                # Create the message server jaas config file
          create_client_properties          # Create the client.properties config
          create_kafka_security             # Create the kafka.security file with the FIPS providers
          create_logs_directory             # Create the logs directory:
          configure_firewall                # Open the firewall for message port 9093
          configure_keystore                # Populate the Java Keystore
          create_server_properties          # Update the /opt/message/config/server.properties
          format_storage_directory          # Format the kafka storage directory
          configure_messaging_yaml          # Set up the local message client in case EVM is actually running on this, Message Server
          restart_services
        rescue AwesomeSpawn::CommandResultError => e
          say(e.result.output)
          say(e.result.error)
          say("")
          say("Failed to Configure the Message Server- #{e}")
          return false
        rescue => e
          say("Failed to Configure the Message Server- #{e}")
          return false
        end
        true
      end

      def restart_services
        say("Starting kafka and configure it to start on reboots ...")
        LinuxAdmin::Service.new("kafka").start.enable
      end

      def ask_for_parameters
        say("\nMessage Server Parameters:\n\n")

        @message_server_host       = ask_for_ip_or_hostname("Message Server Hostname", message_server_host)
        @message_keystore_username = ask_for_string("Message Keystore Username", message_keystore_username)
        @message_keystore_password = ask_for_messaging_password("Message Keystore Password")
        @message_persistent_disk   = ask_for_persistent_disk
      end

      def ask_for_persistent_disk
        choose_disk if use_new_disk
      end

      def use_new_disk
        agree("Configure a new persistent disk volume? (optional) (Y/N): ")
      end

      def choose_disk
        ask_for_disk("Persistent disk")
      end

      def show_parameters
        say("\nMessage Server Configuration:\n")
        say("Message Server Details:\n")
        say("    Message Server Hostname: #{message_server_host}\n")
        say("  Message Keystore Username: #{message_keystore_username}\n")
        say("    Persistent message disk: #{message_persistent_disk.path}\n") if message_persistent_disk
      end

      def unconfigure
        super

        unconfigure_firewall
        deactivate_services
      end

      def self.configured?
        LinuxAdmin::Service.new("kafka").running?
      end

      private

      def my_ipaddr
        LinuxAdmin::IpAddress.new.address
      end

      def my_hostname
        LinuxAdmin::Hosts.new.hostname
      end

      def configure_persistent_disk
        return true unless message_persistent_disk

        say(__method__.to_s.tr("_", " ").titleize)

        deactivate_services # Just in case they are running.

        FileUtils.mkdir_p(PERSISTENT_DIRECTORY)
        LogicalVolumeManagement.new(:disk => message_persistent_disk, :mount_point => PERSISTENT_DIRECTORY, :name => PERSISTENT_NAME).setup
        FileUtils.chmod(0o755, PERSISTENT_DIRECTORY)
        FileUtils.chown("kafka", "kafka", PERSISTENT_DIRECTORY)

        true
      end

      def activate_new_persistent_disk
        return true unless message_persistent_disk

        say(__method__.to_s.tr("_", " ").titleize)

        data = File.read(server_properties_path)
        data.gsub!(/^log.dirs=.*$/, "log.dirs=#{PERSISTENT_DIRECTORY}")
        File.write(server_properties_path, data)

        true
      end

      def create_jaas_config
        say(__method__.to_s.tr("_", " ").titleize)

        content = <<~JAAS
          KafkaServer {
            org.apache.kafka.common.security.plain.PlainLoginModule required
            username=#{message_keystore_username}
            password=#{jaas_quote(message_keystore_password)}
            user_admin=#{jaas_quote(message_keystore_password)} ;
          };

          KafkaClient {
            org.apache.kafka.common.security.plain.PlainLoginModule required
            username=#{message_keystore_username}
            password=#{jaas_quote(message_keystore_password)} ;
          };
        JAAS

        File.write(jaas_config_path, content) unless file_found?(jaas_config_path)
      end

      def create_logs_directory
        say(__method__.to_s.tr("_", " ").titleize)

        return if file_found?(LOGS_DIR)

        FileUtils.mkdir_p(LOGS_DIR)
        FileUtils.chmod(0o755, LOGS_DIR)
        FileUtils.chown("kafka", "kafka", LOGS_DIR)
      end

      def configure_firewall
        say(__method__.to_s.tr("_", " ").titleize)

        modify_firewall(:add_port)
      end

      def configure_keystore
        say(__method__.to_s.tr("_", " ").titleize)

        return if files_found?(keystore_files)

        keystore_params = assemble_keystore_params

        FileUtils.mkdir_p(keystore_dir_path) unless keystore_dir_path.directory?

        # Generate a PKCS12 keystore and key pair, creating keystore.p12 (JKS is not allowed in FIPS mode)
        # :stdin_data provides the -storepass twice to confirm and an extra CR to accept the same password for -keypass
        AwesomeSpawn.run!("keytool", :params => keystore_params, :stdin_data => "#{message_keystore_password}\n#{message_keystore_password}\n\n")

        # Use openssl to create a new CA cert, creating ca-cert and ca-key
        AwesomeSpawn.run!("openssl", :env    => {"PASSWORD" => message_keystore_password},
                                     :params => ["req", "-new", "-x509", {"-keyout"  => ca_key_path,
                                                                          "-out"     => ca_cert_path,
                                                                          "-days"    => 10_000,
                                                                          "-passout" => "env:PASSWORD",
                                                                          "-subj"    => '/CN=ApplianceCA'}])

        # Import the CA cert into the trust store, creating truststore.p12
        # :stdin_data provides the -storepass argument and yes to confirm
        AwesomeSpawn.run!("keytool", :params     => {"-keystore"  => truststore_path,
                                                     "-storetype" => "PKCS12",
                                                     "-alias"     => "CARoot",
                                                     "-import"    => nil,
                                                     "-file"      => ca_cert_path},
                                     :stdin_data => "#{message_keystore_password}\n#{message_keystore_password}\nyes\n")

        # Generate a certificate signing request (CSR) for an existing Java keystore, creating cert-file
        # :stdin_data provides the -storepass argument
        # -ext copies the SAN into the CSR, since keytool -certreq does not carry it over from the keystore entry
        AwesomeSpawn.run!("keytool", :params     => {"-keystore"  => keystore_path,
                                                     "-storetype" => "PKCS12",
                                                     "-alias"     => keystore_params["-alias"],
                                                     "-certreq"   => nil,
                                                     "-ext"       => keystore_params["-ext"],
                                                     "-file"      => cert_file_path},
                                     :stdin_data => "#{message_keystore_password}\n")

        # Use openssl to sign the certificate with the "CA" certificate, creating ca-cert.srl and cert-signed
        # -copy_extensions keeps the SAN from the CSR; openssl x509 -req drops all CSR extensions otherwise
        AwesomeSpawn.run!("openssl", :env    => {"PASSWORD" => message_keystore_password},
                                     :params => ["x509", "-req", {"-CA"              => ca_cert_path,
                                                                  "-CAkey"           => ca_key_path,
                                                                  "-in"              => cert_file_path,
                                                                  "-out"             => cert_signed_path,
                                                                  "-days"            => 10_000,
                                                                  "-CAcreateserial"  => nil,
                                                                  "-copy_extensions" => "copy",
                                                                  "-passin"          => "env:PASSWORD"}])

        # Import a root or intermediate CA certificate to an existing PKCS12 keystore, updating keystore.p12
        # :stdin_data provides the -storepass argument and yes to confirm
        AwesomeSpawn.run!("keytool", :params     => {"-keystore"  => keystore_path,
                                                     "-storetype" => "PKCS12",
                                                     "-alias"     => "CARoot",
                                                     "-import"    => nil,
                                                     "-file"      => ca_cert_path},
                                     :stdin_data => "#{message_keystore_password}\nyes\n")

        # Import a signed primary certificate to an existing PKCS12 keystore, updating keystore.p12
        # :stdin_data provides the -storepass argument
        AwesomeSpawn.run!("keytool", :params     => {"-keystore"  => keystore_path,
                                                     "-storetype" => "PKCS12",
                                                     "-alias"     => keystore_params["-alias"],
                                                     "-import"    => nil,
                                                     "-file"      => cert_signed_path},
                                     :stdin_data => "#{message_keystore_password}\n")
      end

      def create_server_properties
        say(__method__.to_s.tr("_", " ").titleize)

        if message_server_host.ipaddress?
          ident_algorithm = ""
          client_auth = "none"
        else
          ident_algorithm = "HTTPS"
          client_auth = "required"
        end

        content = <<~SERVER_PROPERTIES

          listeners=SASL_SSL://:#{message_server_port},CONTROLLER://localhost:9094
          advertised.listeners=SASL_SSL://#{message_server_host}:#{message_server_port}
          controller.quorum.bootstrap.servers=localhost:9094
          inter.broker.listener.name=SASL_SSL
          listener.security.protocol.map=CONTROLLER:PLAINTEXT,SASL_SSL:SASL_SSL

          ssl.endpoint.identification.algorithm=#{ident_algorithm}
          ssl.keystore.location=#{keystore_path}
          ssl.keystore.password=#{properties_escape(message_keystore_password)}
          ssl.keystore.type=PKCS12
          ssl.key.password=#{properties_escape(message_keystore_password)}

          ssl.truststore.location=#{truststore_path}
          ssl.truststore.password=#{properties_escape(message_keystore_password)}
          ssl.truststore.type=PKCS12

          ssl.enabled.protocols=TLSv1.2,TLSv1.3
          ssl.protocol=TLSv1.3

          ssl.client.auth=#{client_auth}

          sasl.enabled.mechanisms=PLAIN
          sasl.mechanism.inter.broker.protocol=PLAIN
        SERVER_PROPERTIES

        return if file_contains?(server_properties_path, content)

        FileUtils.cp(server_properties_sample_path, server_properties_path)
        File.write(server_properties_path, content, :mode => "a")

        activate_new_persistent_disk
      end

      def format_storage_directory
        say(__method__.to_s.tr("_", " ").titleize)

        cluster_id = AwesomeSpawn.run!("#{BIN_DIR}/kafka-storage.sh", :params => ["random-uuid"]).output.strip
        AwesomeSpawn.run!("#{BIN_DIR}/kafka-storage.sh", :params => ["format", {"-t" => cluster_id, "-c" => server_properties_path, "--standalone" => nil}])
        FileUtils.chown_R("kafka", "kafka", storage_directory) if File.exist?(storage_directory)
      end

      def storage_directory
        return PERSISTENT_DIRECTORY if message_persistent_disk

        log_dirs = File.read(server_properties_path)[/^log\.dirs=(.*)$/, 1] if File.exist?(server_properties_path)
        log_dirs ? Pathname.new(log_dirs.strip) : DATA_DIRECTORY
      end

      def unconfigure_firewall
        say(__method__.to_s.tr("_", " ").titleize)

        modify_firewall(:remove_port)
      end

      def deactivate_services
        say(__method__.to_s.tr("_", " ").titleize)

        LinuxAdmin::Service.new("kafka").stop
      end

      def assemble_keystore_params
        keystore_params = {"-keystore"  => keystore_path,
                           "-storetype" => "PKCS12",
                           "-validity"  => 10_000,
                           "-genkey"    => nil,
                           "-keyalg"    => "RSA",
                           "-keysize"   => 2048}

        keystore_params["-alias"] = message_server_host
        keystore_params["-ext"] = "san=#{subject_alternative_names.join(",")}"

        keystore_params["-dname"] = "cn=#{keystore_params["-alias"]}"

        keystore_params
      end

      # Hostname/IP the clients use, plus localhost and this appliance's address
      # so that TLS endpoint verification succeeds for local and inter-broker connections.
      def subject_alternative_names
        host_san = message_server_host.ipaddress? ? "ip:#{message_server_host}" : "dns:#{message_server_host}"
        [host_san, "dns:localhost", "ip:127.0.0.1", "ip:::1", ("ip:#{my_ipaddr}" if my_ipaddr)].compact.uniq
      end

      def modify_firewall(action)
        AwesomeSpawn.run!("firewall-cmd", :params => {action => "#{message_server_port}/tcp", :permanent => nil})
        AwesomeSpawn.run!("firewall-cmd --reload")
      end
    end
  end
end
