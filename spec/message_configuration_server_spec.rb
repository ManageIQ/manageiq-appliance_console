require 'tempfile'

describe ManageIQ::ApplianceConsole::MessageServerConfiguration do
  let(:message_keystore_username) { "admin" }
  let(:message_keystore_password) { "super_secret" }
  subject { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password) }
  let(:subject_ip) { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password, :message_server_host => "192.0.2.0") }
  let(:subject_persistent_disk) { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password, :message_server_host => "192.0.2.0", :message_persistent_disk => "/tmp/disk") }

  before do
    @spec_name = File.basename(__FILE__).split(".rb").first.freeze
    @tmp_base_dir = Pathname.new(Dir.mktmpdir)
    @tmp_miq_config_dir = Pathname.new(Dir.mktmpdir)
    @this = ManageIQ::ApplianceConsole::MessageConfiguration
    @this_server = ManageIQ::ApplianceConsole::MessageServerConfiguration
    @keystore_path = Pathname.new("#{@tmp_base_dir}/config/keystore/keystore.p12")
    stub_const("#{@this}::BASE_DIR", @tmp_base_dir)
    stub_const("#{@this}::LOGS_DIR", "#{@tmp_base_dir}/logs")
    stub_const("#{@this}::CONFIG_DIR", "#{@tmp_base_dir}/config")
    stub_const("#{@this}::SAMPLE_CONFIG_DIR", "#{@tmp_base_dir}/config-sample")
    stub_const("#{@this}::MIQ_CONFIG_DIR", "#{@tmp_base_dir}/config-sample")
    stub_const("#{@this_server}::PERSISTENT_DIRECTORY", "#{@tmp_base_dir}/kafka_persistent_data")

    FileUtils.mkdir_p("#{@tmp_base_dir}/config/keystore")
    FileUtils.mkdir_p("#{@tmp_base_dir}/config-sample")

    allow(LinuxAdmin::Hosts).to receive(:new).and_return(double(:hostname => 'my-host-name.example.com'))
    allow(LinuxAdmin::IpAddress).to receive(:new).and_return(double(:address => '192.0.2.10'))
  end

  after do
    FileUtils.rm_rf(@tmp_base_dir)
    FileUtils.rm_rf(@tmp_miq_config_dir)
  end

  describe "#ask_questions" do
    before do
      allow(subject).to receive(:agree).and_return(true)
      allow(subject).to receive(:host_resolvable?).and_return(true)
      allow(subject).to receive(:host_reachable?).and_return(true)
      allow(subject).to receive(:message_server_configured?).and_return(false)
    end

    context "when not using a new persistent disk" do
      before do
        expect(subject).to receive(:use_new_disk).and_return(false)
      end

      it "should prompt for message_keystore_username and message_keystore_password" do
        expect(subject).to receive(:ask_for_ip_or_hostname).with("Message Server Hostname", "my-host-name.example.com").and_return("my-host-name.example.com")
        expect(subject).to receive(:ask_for_string).with("Message Keystore Username", message_keystore_username).and_return("admin")
        expect(subject).to receive(:just_ask).with(/Message Keystore Password/i, anything).twice.and_return("top_secret")

        allow(subject).to receive(:say).at_least(5).times

        expect(subject.send(:ask_questions)).to be_truthy
      end

      it "should re-prompt when an empty message_keystore_password is given" do
        expect(subject).to receive(:ask_for_ip_or_hostname).with("Message Server Hostname", "my-host-name.example.com").and_return("my-host-name.example.com")
        expect(subject).to receive(:ask_for_string).with("Message Keystore Username", message_keystore_username).and_return("admin")
        expect(subject).to receive(:just_ask).with(/Message Keystore Password/i, anything).and_return("")
        expect(subject).to receive(:just_ask).with(/Message Keystore Password/i, anything).twice.and_return("top_secret")
        expect(subject).to receive(:say).with("\nPassword can not be empty, please try again")

        allow(subject).to receive(:say).at_least(5).times

        expect(subject.send(:ask_questions)).to be_truthy
      end

      it "should display Server Hostname and Keystore Username" do
        allow(subject).to receive(:ask_for_ip_or_hostname).with("Message Server Hostname", "my-host-name.example.com").and_return("my-host-name.example.com")
        allow(subject).to receive(:ask_for_string).with("Message Keystore Username", message_keystore_username).and_return("admin")
        expect(subject).to receive(:just_ask).with(/Message Keystore Password/i, anything).twice.and_return("top_secret")

        expect(subject).to receive(:say).with("\nMessage Server Parameters:\n\n")
        expect(subject).to receive(:say).with("\nMessage Server Configuration:\n")
        expect(subject).to receive(:say).with("Message Server Details:\n")
        expect(subject).to receive(:say).with("    Message Server Hostname: my-host-name.example.com\n")
        expect(subject).to receive(:say).with("  Message Keystore Username: admin\n")

        expect(subject.send(:ask_questions)).to be_truthy
      end
    end

    context "when using a new persistent disk" do
      before do
        expect(subject).to receive(:use_new_disk).and_return(true)
      end

      it "should prompt for message_keystore_username, message_keystore_password and persistent disk" do
        message_persistent_disk = LinuxAdmin::Disk.new(:path => "/tmp/disk")
        expect(subject).to receive(:ask_for_ip_or_hostname).with("Message Server Hostname", "my-host-name.example.com").and_return("my-host-name.example.com")
        expect(subject).to receive(:ask_for_string).with("Message Keystore Username", message_keystore_username).and_return("admin")
        expect(subject).to receive(:just_ask).with(/Message Keystore Password/i, anything).twice.and_return("top_secret")
        expect(subject).to receive(:ask_for_disk).with("Persistent disk").and_return(message_persistent_disk)

        allow(subject).to receive(:say).at_least(5).times

        expect(subject.send(:ask_questions)).to be_truthy
      end
    end
  end

  describe "#configure_persistent_disk" do
    it "configure the new persistent disk" do
      expect(subject_persistent_disk).to receive(:say).with("Configure Persistent Disk")
      expect(subject_persistent_disk).to receive(:deactivate_services)
      expect(FileUtils).to receive(:chown).with("kafka", "kafka", @this_server::PERSISTENT_DIRECTORY)
      expect(ManageIQ::ApplianceConsole::LogicalVolumeManagement).to receive(:new).and_return(double(@spec_name, :setup => true))
      expect(subject_persistent_disk.send(:configure_persistent_disk)).to be_truthy
      expect(File.directory?(@this_server::PERSISTENT_DIRECTORY)).to be_truthy
    end

    it "if no persistent disk is specified it will not be configured" do
      expect(subject).not_to receive(:say)
      expect(subject).not_to receive(:deactivate_services)
      expect(FileUtils).not_to receive(:chown)
      expect(ManageIQ::ApplianceConsole::LogicalVolumeManagement).not_to receive(:new)
      expect(subject.send(:configure_persistent_disk)).to be_truthy
    end
  end

  describe "#create_jaas_config" do
    before do
      expect(subject).to receive(:say).with("Create Jaas Config")
    end

    it "creates the jaas config file" do
      expect(subject.send(:create_jaas_config)).to be_positive
      expect(subject.jaas_config_path).to exist
    end

    it "correctly populates the jaas config file" do
      content = <<~JAAS
        KafkaServer {
          org.apache.kafka.common.security.plain.PlainLoginModule required
          username=#{message_keystore_username}
          password="#{message_keystore_password}"
          user_admin="#{message_keystore_password}" ;
        };

        KafkaClient {
          org.apache.kafka.common.security.plain.PlainLoginModule required
          username=#{message_keystore_username}
          password="#{message_keystore_password}" ;
        };
      JAAS

      expect(File).to receive(:write).with(subject.jaas_config_path, content)
      expect(subject.send(:create_jaas_config)).to be_nil
    end

    context "with special characters in the password" do
      let(:message_keystore_password) { 'pa ss;w"o=r\\d' }

      it "quotes the password and escapes quotes and backslashes" do
        content = <<~JAAS
          KafkaServer {
            org.apache.kafka.common.security.plain.PlainLoginModule required
            username=#{message_keystore_username}
            password="pa ss;w\\"o=r\\\\d"
            user_admin="pa ss;w\\"o=r\\\\d" ;
          };

          KafkaClient {
            org.apache.kafka.common.security.plain.PlainLoginModule required
            username=#{message_keystore_username}
            password="pa ss;w\\"o=r\\\\d" ;
          };
        JAAS

        expect(File).to receive(:write).with(subject.jaas_config_path, content)
        expect(subject.send(:create_jaas_config)).to be_nil
      end
    end

    it "does not recreate the jaas config file if it already exists" do
      expect(subject).to receive(:say)
      FileUtils.touch(subject.jaas_config_path)
      expect(File).not_to receive(:write)
      expect(subject.send(:create_jaas_config)).to be_nil
    end
  end

  describe "#create_logs_directory" do
    before do
      expect(subject).to receive(:say).with("Create Logs Directory")
    end

    it "creates the logs directory" do
      expect(FileUtils).to receive(:chown).with("kafka", "kafka", @this::LOGS_DIR)
      expect(subject.send(:create_logs_directory)).to be_nil
      expect(File.directory?(@this::LOGS_DIR)).to be_truthy
    end

    it "does not recreate the logs directory if it already exists" do
      expect(subject).to receive(:say)
      FileUtils.touch(@this::LOGS_DIR)
      expect(FileUtils).not_to receive(:mkdir)
      expect(subject.send(:create_logs_directory)).to be_nil
    end
  end

  describe "#create_kafka_security" do
    let(:java_security_file) { Pathname.new(@tmp_base_dir).join("java.security") }

    before do
      expect(subject).to receive(:say).with("Create Kafka Security")
      allow(subject).to receive(:java_security_path).and_return(java_security_file)
    end

    it "numbers the providers after the highest existing fips.provider.N" do
      java_security_file.write(<<~JAVA_SECURITY)
        security.provider.1=SUN
        fips.provider.1=SunPKCS11 ${java.home}/conf/security/nss.fips.cfg
        fips.provider.2=SUN
        fips.provider.3=SunEC
      JAVA_SECURITY

      subject.send(:create_kafka_security)

      expect(subject.kafka_security_path.read).to eq(<<~KAFKA_SECURITY)
        fips.provider.4=SunSASL
        fips.provider.5=JdkSASL
        fips.provider.6=SunJGSS
      KAFKA_SECURITY
    end

    it "starts at 1 when there are no fips providers" do
      java_security_file.write("security.provider.1=SUN\n")

      subject.send(:create_kafka_security)

      expect(subject.kafka_security_path.read).to eq(<<~KAFKA_SECURITY)
        fips.provider.1=SunSASL
        fips.provider.2=JdkSASL
        fips.provider.3=SunJGSS
      KAFKA_SECURITY
    end

    it "only adds the providers that are not already present" do
      java_security_file.write(<<~JAVA_SECURITY)
        fips.provider.1=SUN
        fips.provider.2=JdkSASL
      JAVA_SECURITY

      subject.send(:create_kafka_security)

      expect(subject.kafka_security_path.read).to eq(<<~KAFKA_SECURITY)
        fips.provider.3=SunSASL
        fips.provider.4=SunJGSS
      KAFKA_SECURITY
    end

    it "does not create the file when all providers are already present" do
      java_security_file.write(<<~JAVA_SECURITY)
        fips.provider.1=SunSASL
        fips.provider.2=JdkSASL
        fips.provider.3=SunJGSS
      JAVA_SECURITY
      expect(subject).to receive(:say).with(/already present/)

      subject.send(:create_kafka_security)

      expect(subject.kafka_security_path).not_to exist
    end

    it "does not create the file when java.security cannot be found" do
      allow(subject).to receive(:java_security_path).and_return(nil)
      expect(subject).to receive(:say).with(/Unable to locate/)

      subject.send(:create_kafka_security)

      expect(subject.kafka_security_path).not_to exist
    end

    it "does not recreate the file if it already exists" do
      expect(subject).to receive(:say).with(/already exists/)
      FileUtils.touch(subject.kafka_security_path)
      expect(File).not_to receive(:write)

      subject.send(:create_kafka_security)
    end
  end

  describe "#configure_firewall" do
    before do
      expect(subject).to receive(:say).with("Configure Firewall")
    end

    it "will issue the firewall commands to add the kafka ports" do
      expect(AwesomeSpawn).to receive(:run!).with("firewall-cmd", {:params => {:add_port => "9093/tcp", :permanent => nil}})

      expect(AwesomeSpawn).to receive(:run!).with("firewall-cmd --reload")
      expect(subject.send(:configure_firewall)).to be_nil
    end
  end

  describe "#configure_keystore" do
    subject { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password, :message_server_host => message_server_host) }

    shared_examples "configure keystore" do
      it "creates and populates the keystore directory" do
        allow(AwesomeSpawn).to receive(:run!).exactly(7).times

        expect(AwesomeSpawn).to receive(:run!)
          .with("keytool", :params     => {"-keystore"  => @keystore_path,
                                           "-storetype" => "PKCS12",
                                           "-validity"  => 10_000,
                                           "-genkey"    => nil,
                                           "-keyalg"    => "RSA",
                                           "-keysize"   => 2048,
                                           "-alias"     => ks_alias,
                                           "-dname"     => "cn=#{ks_alias}",
                                           "-ext"       => ext},
                           :stdin_data => "#{message_keystore_password}\n#{message_keystore_password}\n\n")
        expect(subject.send(:configure_keystore)).to be_nil
        expect(File.directory?(subject.keystore_dir_path)).to be_truthy
      end

      it "carries the SAN through the CSR and the signed certificate" do
        allow(AwesomeSpawn).to receive(:run!)

        expect(AwesomeSpawn).to receive(:run!)
          .with("keytool", hash_including(:params => hash_including("-certreq" => nil, "-ext" => ext)))
        expect(AwesomeSpawn).to receive(:run!)
          .with("openssl", hash_including(:params => ["x509", "-req", hash_including("-copy_extensions" => "copy")]))
        subject.send(:configure_keystore)
      end

      it "does not recreate the keystore files if they already exists" do
        subject.keystore_files.each { |f| FileUtils.touch(f) }
        expect(AwesomeSpawn).not_to receive(:run!)
        expect(subject).to receive(:say).exactly(7).times
        expect(subject.send(:configure_keystore)).to be_nil
      end
    end

    before do
      expect(subject).to receive(:say).with("Configure Keystore")
    end

    context "with hostname" do
      let(:ks_alias) { "my-host-name.example.com" }
      let(:message_server_host) { ks_alias }
      let(:ext) { "san=dns:my-host-name.example.com,dns:localhost,ip:127.0.0.1,ip:::1,ip:192.0.2.10" }

      include_examples "configure keystore"
    end

    context "with an ip address" do
      let(:ks_alias) { "192.0.2.10" }
      let(:message_server_host) { ks_alias }
      let(:ext) { "san=ip:192.0.2.10,dns:localhost,ip:127.0.0.1,ip:::1" }

      include_examples "configure keystore"
    end
  end

  describe "#create_server_properties" do
    subject { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password, :message_server_host => message_server_host) }

    let(:content) do
      <<~SERVER_PROPERTIES

        listeners=SASL_SSL://:9093,CONTROLLER://localhost:9094
        advertised.listeners=SASL_SSL://#{subject.message_server_host}:9093
        controller.quorum.bootstrap.servers=localhost:9094
        inter.broker.listener.name=SASL_SSL
        listener.security.protocol.map=CONTROLLER:PLAINTEXT,SASL_SSL:SASL_SSL

        ssl.endpoint.identification.algorithm=#{ident_algorithm}
        ssl.keystore.location=#{subject.keystore_path}
        ssl.keystore.password=#{message_keystore_password}
        ssl.keystore.type=PKCS12
        ssl.key.password=#{message_keystore_password}

        ssl.truststore.location=#{subject.truststore_path}
        ssl.truststore.password=#{message_keystore_password}
        ssl.truststore.type=PKCS12

        ssl.enabled.protocols=TLSv1.2,TLSv1.3
        ssl.protocol=TLSv1.3

        ssl.client.auth=#{client_auth}

        sasl.enabled.mechanisms=PLAIN
        sasl.mechanism.inter.broker.protocol=PLAIN
      SERVER_PROPERTIES
    end

    before do
      FileUtils.touch(subject.server_properties_sample_path)
      FileUtils.touch(subject.server_properties_path)

      expect(subject).to receive(:say).with("Create Server Properties")
    end

    shared_examples "service properties file" do
      it "creates the service properties config file" do
        expect(subject.send(:create_server_properties)).to be_truthy
        expect(subject.server_properties_path).to exist
      end

      it "correctly populates the server properties config file" do
        expect(File).to receive(:write).with(subject.server_properties_path, content, :mode => "a")
        expect(subject.send(:create_server_properties)).to be_truthy
      end

      it "does not recreate the server properties config file if it already exists" do
        expect(subject).to receive(:say)
        File.write(subject.server_properties_path, content, :mode => "a")
        expect(File).not_to receive(:write)
        expect(subject.send(:create_server_properties)).to be_nil
      end
    end

    context "with hostname" do
      let(:ident_algorithm) { "HTTPS" }
      let(:client_auth) { "required" }
      let(:message_server_host) { "my-kafka-server.example.com" }
      include_examples "service properties file"
    end
  end

  describe "#format_storage_directory" do
    let(:cluster_id) { "K6kQWJ_xSn-n7uU7l2Qo2A" }
    let(:storage_dir) { Pathname.new("#{@tmp_base_dir}/data") }

    before do
      expect(subject).to receive(:say).with("Format Storage Directory")
      FileUtils.mkdir_p(storage_dir)
      allow(subject).to receive(:storage_directory).and_return(storage_dir)
    end

    it "formats the storage directory with a generated cluster id" do
      expect(AwesomeSpawn).to receive(:run!)
        .with("/opt/kafka/bin/kafka-storage.sh", :params => ["random-uuid"])
        .and_return(double(:output => "#{cluster_id}\n"))

      expect(AwesomeSpawn).to receive(:run!)
        .with("/opt/kafka/bin/kafka-storage.sh", :params => ["format", {"-t" => cluster_id, "-c" => subject.server_properties_path, "--standalone" => nil}])

      expect(FileUtils).to receive(:chown_R).with("kafka", "kafka", storage_dir)

      subject.send(:format_storage_directory)
    end
  end

  describe "#configured?" do
    it "returns true if the kafka service is running" do
      kafka = LinuxAdmin::Service.new("kafka")
      expect(kafka).to receive(:running?).and_return(true)
      expect(LinuxAdmin::Service).to receive(:new).with("kafka").and_return(kafka)

      expect(described_class.configured?).to be_truthy
    end

    it "returns false if the kafka service is not running" do
      kafka = LinuxAdmin::Service.new("kafka")
      expect(kafka).to receive(:running?).and_return(false)
      expect(LinuxAdmin::Service).to receive(:new).with("kafka").and_return(kafka)

      expect(described_class.configured?).not_to be_truthy
    end
  end

  describe "#initialize" do
    context "when --message-server-host is not specified" do
      subject { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password) }

      it "sets message_server_host to my hostname" do
        expect(LinuxAdmin::Hosts).to receive(:new).and_return(double(:hostname => "my-hostname"))

        expect(subject.message_server_host).to eq("my-hostname")
      end
    end

    context "when --message-server-host is specified" do
      subject { described_class.new(:message_keystore_username => message_keystore_username, :message_keystore_password => message_keystore_password, :message_server_host => "192.0.2.1") }

      it "sets message_server_host to the provided value" do
        expect(subject.message_server_host).to eq("192.0.2.1")
      end
    end
  end
end
