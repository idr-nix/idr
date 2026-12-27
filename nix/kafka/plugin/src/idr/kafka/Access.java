package idr.kafka;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.io.InputStream;
import java.net.Inet6Address;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.Collection;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Properties;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.concurrent.ExecutionException;
import java.util.stream.Collectors;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.AdminClientConfig;
import org.apache.kafka.clients.admin.AlterConfigOp;
import org.apache.kafka.clients.admin.Config;
import org.apache.kafka.clients.admin.ConfigEntry;
import org.apache.kafka.clients.admin.DescribeClusterOptions;
import org.apache.kafka.clients.admin.ListTopicsOptions;
import org.apache.kafka.clients.admin.NewPartitionReassignment;
import org.apache.kafka.clients.admin.NewPartitions;
import org.apache.kafka.clients.admin.NewTopic;
import org.apache.kafka.clients.admin.TopicDescription;
import org.apache.kafka.common.Node;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.TopicPartitionInfo;
import org.apache.kafka.common.acl.AccessControlEntry;
import org.apache.kafka.common.acl.AclBinding;
import org.apache.kafka.common.acl.AclBindingFilter;
import org.apache.kafka.common.acl.AclOperation;
import org.apache.kafka.common.acl.AclPermissionType;
import org.apache.kafka.common.config.ConfigDef;
import org.apache.kafka.common.config.ConfigResource;
import org.apache.kafka.common.errors.TopicExistsException;
import org.apache.kafka.common.internals.Topic;
import org.apache.kafka.common.resource.PatternType;
import org.apache.kafka.common.resource.ResourcePattern;
import org.apache.kafka.common.resource.ResourceType;
import org.apache.kafka.storage.internals.log.LogConfig;

/**
 * Applies the brokers' declared topics and ACL bindings, from a unit of each
 * broker's workload. It acts only while its broker's instance holds the mesh
 * lease, and only while the service follows this instance's declaration, which
 * the mesh's check tells. It checks both before each write.
 * It connects to its own broker, as the brokers' own principal,
 * a super user. Topics that are not declared stay as they are; the ACL
 * bindings are those declared and no others.
 *
 * <p>run PARAMETERS keeps applying and writes its metrics; verify DECLARATION
 * checks a declaration with Kafka's own rules while the machine is built.
 */
public final class Access {
  private static final ObjectMapper JSON = new ObjectMapper();
  private static final int VERSION = 1;
  // An operator's reassignment sets these on the topic, and its --verify
  // removes them. Without them, its throttle limits nothing.
  private static final Set<String> THROTTLES = Set.of("leader.replication.throttled.replicas", "follower.replication.throttled.replicas");

  private record Declared(int partitions, short replicationFactor, Map<String, String> config) {}

  private record Declaration(boolean authorization, Map<String, Declared> topics, Set<AclBinding> acls) {}

  /** The pass's outcome: steps that failed, topics refused, and whether it stopped early. */
  private static final class Pass {
    int failed;
    boolean stopped;
    final Map<String, String> refused = new TreeMap<>();
  }

  private static final class Stop extends Exception {
    private static final long serialVersionUID = 1L;

    Stop(String reason) {
      super(reason);
    }
  }

  private final Declaration declaration;
  private final List<String> check;
  private final Path lease;
  private final Path metrics;
  private final Path registry;
  private final String clusterId;
  private final int port;
  private Admin admin;
  private String last = "";
  private Map<String, String> refused = Map.of();

  private Access(JsonNode parameters) throws IOException {
    declaration = read(Path.of(parameters.get("declaration").asText()));
    check = new ArrayList<>();
    parameters.get("check").forEach(argument -> check.add(argument.asText()));
    lease = Path.of(parameters.get("lease").asText());
    metrics = Path.of(parameters.get("metrics").asText());
    registry = parameters.path("registry").isTextual() ? Path.of(parameters.get("registry").asText()) : null;
    clusterId = parameters.path("clusterId").asText();
    port = parameters.get("port").asInt();
  }

  public static void main(String[] arguments) throws Exception {
    if (arguments.length == 2 && arguments[0].equals("run")) {
      new Access(JSON.readTree(Path.of(arguments[1]).toFile())).run(Integer.getInteger("idr.kafka.interval", 15));
    } else if (arguments.length == 2 && arguments[0].equals("verify")) {
      verify(read(Path.of(arguments[1])));
    } else {
      System.err.println("Usage: Access run PARAMETERS | verify DECLARATION");
      System.exit(2);
    }
  }

  private static Declaration read(Path path) throws IOException {
    JsonNode root = JSON.readTree(path.toFile());
    if (root.path("version").asInt() != VERSION) {
      throw new IOException(path + ": a declaration of another version");
    }
    Map<String, Declared> topics = new TreeMap<>();
    for (Map.Entry<String, JsonNode> topic : root.get("topics").properties()) {
      Map<String, String> config = new TreeMap<>();
      topic.getValue().get("config").properties().forEach(entry -> config.put(entry.getKey(), entry.getValue().asText()));
      topics.put(topic.getKey(), new Declared(topic.getValue().get("partitions").asInt(), (short) topic.getValue().get("replicationFactor").asInt(), config));
    }
    Set<AclBinding> acls = new HashSet<>();
    for (JsonNode acl : root.get("acls")) {
      acls.add(new AclBinding(
          new ResourcePattern(ResourceType.valueOf(acl.get("resourceType").asText()), acl.get("resourceName").asText(), PatternType.valueOf(acl.get("patternType").asText())),
          new AccessControlEntry(acl.get("principal").asText(), acl.get("host").asText(), AclOperation.valueOf(acl.get("operation").asText()), AclPermissionType.valueOf(acl.get("permission").asText()))));
    }
    return new Declaration(root.get("authorization").asBoolean(), topics, acls);
  }

  // LogConfig is Kafka's internal class; a release that moves it fails the
  // build here rather than the brokers at runtime.
  private static void verify(Declaration declaration) {
    declaration.topics().forEach((name, topic) -> {
      Topic.validate(name);
      try {
        LogConfig.validate(topic.config());
      } catch (RuntimeException e) {
        throw new IllegalArgumentException("Topic " + name + ": " + e.getMessage(), e);
      }
    });
  }

  private void run(int interval) throws InterruptedException {
    long applied = 0;
    while (true) {
      boolean holder = holds();
      String state = followed();
      boolean current = state == null;
      Pass pass = null;
      if (holder && current) {
        pass = pass();
        if (pass.failed == 0 && !pass.stopped) {
          applied = System.currentTimeMillis() / 1000;
        }
      }
      String now = !holder ? "Another instance holds the lease" : current ? "Applying this instance's declaration" : state;
      if (!now.equals(last)) {
        log(now);
        last = now;
      }
      write(holder, current, applied, pass);
      Thread.sleep(interval * 1000L);
    }
  }

  private boolean holds() {
    try {
      JsonNode written = JSON.readTree(lease.toFile());
      return written.path("version").asInt() == VERSION
          && written.path("held").asBoolean()
          && System.currentTimeMillis() / 1000 < written.path("until").asLong();
    } catch (IOException e) {
      return false;
    }
  }

  // Null while the service follows this instance's declaration, else why not.
  private String followed() {
    try {
      Process process = new ProcessBuilder(check).redirectError(ProcessBuilder.Redirect.INHERIT).start();
      String output;
      try (InputStream out = process.getInputStream()) {
        output = new String(out.readAllBytes(), StandardCharsets.UTF_8).strip();
      }
      return process.waitFor() == 0 ? null : output;
    } catch (IOException e) {
      return "Cannot tell whether the service follows this instance's declaration: " + e.getMessage();
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      return "Interrupted";
    }
  }

  private void mayWrite() throws Stop {
    if (!holds()) {
      throw new Stop("The lease went to another instance");
    }
    String state = followed();
    if (state != null) {
      throw new Stop(state);
    }
  }

  private Admin admin() throws IOException {
    if (admin == null) {
      Properties properties = new Properties();
      properties.put(AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG, "[" + meshAddress() + "]:" + port);
      properties.put(AdminClientConfig.CLIENT_ID_CONFIG, "idr-kafka-access");
      properties.put(AdminClientConfig.REQUEST_TIMEOUT_MS_CONFIG, "10000");
      properties.put(AdminClientConfig.DEFAULT_API_TIMEOUT_MS_CONFIG, "20000");
      admin = Admin.create(properties);
    }
    return admin;
  }

  private static String meshAddress() throws IOException {
    NetworkInterface mesh = NetworkInterface.getByName("idr-mesh");
    if (mesh != null) {
      for (InterfaceAddress address : mesh.getInterfaceAddresses()) {
        if (address.getAddress() instanceof Inet6Address inet6 && !inet6.isLinkLocalAddress() && address.getNetworkPrefixLength() == 128) {
          return inet6.getHostAddress().replaceAll("%.*", "");
        }
      }
    }
    throw new IOException("No mesh address on idr-mesh");
  }

  private Pass pass() {
    Pass pass = new Pass();
    try {
      topics(pass);
      if (declaration.authorization()) {
        acls(pass);
      }
    } catch (Stop stop) {
      pass.stopped = true;
      log(stop.getMessage() + ": the pass ends");
    } catch (IOException | ExecutionException e) {
      pass.failed++;
      log("Cannot read the cluster's state: " + cause(e));
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      pass.stopped = true;
    }
    return pass;
  }

  private void topics(Pass pass) throws Stop, IOException, ExecutionException, InterruptedException {
    Admin admin = admin();
    // Read before the topics' replicas, which a move that ends meanwhile changes.
    Set<String> moving = moving(admin);
    Set<String> present = admin.listTopics(new ListTopicsOptions().listInternal(true)).names().get();
    Set<String> existing = new TreeSet<>(declaration.topics().keySet());
    existing.retainAll(present);
    Map<String, TopicDescription> described = existing.isEmpty() ? Map.of() : admin.describeTopics(existing).allTopicNames().get();
    List<ConfigResource> resources = existing.stream().map(name -> new ConfigResource(ConfigResource.Type.TOPIC, name)).toList();
    Map<ConfigResource, Config> configs = resources.isEmpty() ? Map.of() : admin.describeConfigs(resources).all().get();
    for (Map.Entry<String, Declared> entry : declaration.topics().entrySet()) {
      String name = entry.getKey();
      Declared topic = entry.getValue();
      if (!present.contains(name)) {
        step(pass, "create topic " + name, () -> {
          try {
            admin.createTopics(List.of(new NewTopic(name, Optional.of(topic.partitions()), Optional.of(topic.replicationFactor())).configs(topic.config()))).all().get();
          } catch (ExecutionException e) {
            // Created meanwhile: the next pass compares it.
            if (!(e.getCause() instanceof TopicExistsException)) {
              throw e;
            }
          }
        });
        continue;
      }
      List<TopicPartitionInfo> partitions = described.get(name).partitions();
      Set<Integer> factors = partitions.stream().map(partition -> partition.replicas().size()).collect(Collectors.toCollection(TreeSet::new));
      // A moving partition has its old and new replicas, and Kafka would give
      // an added partition as many for good.
      boolean settled = !moving.contains(name);
      if (topic.partitions() < partitions.size()) {
        pass.refused.put(name, "it has " + partitions.size() + " partitions, more than the declared " + topic.partitions() + ", and Kafka removes none");
      } else if (settled && !factors.equals(Set.of((int) topic.replicationFactor()))) {
        pass.refused.put(name, "its replication factor is " + factors + ", not the declared " + topic.replicationFactor() + ": change it by a reassignment");
      } else if (settled && topic.partitions() > partitions.size() && !moving(admin).contains(name)) {
        // A move can start during the pass. A later pass adds them then. That
        // read comes before the step, whose checks directly precede the write.
        step(pass, "add partitions to topic " + name + ", up to " + topic.partitions(), () ->
            admin.createPartitions(Map.of(name, NewPartitions.increaseTo(topic.partitions()))).all().get());
      }
      ConfigResource resource = new ConfigResource(ConfigResource.Type.TOPIC, name);
      Map<String, String> overridden = new HashMap<>();
      for (ConfigEntry config : configs.get(resource).entries()) {
        if (config.source() == ConfigEntry.ConfigSource.DYNAMIC_TOPIC_CONFIG) {
          overridden.put(config.name(), config.value());
        }
      }
      List<AlterConfigOp> changes = new ArrayList<>();
      topic.config().forEach((key, value) -> {
        if (!reported(key, value).equals(overridden.get(key)) && (settled || !THROTTLES.contains(key))) {
          changes.add(new AlterConfigOp(new ConfigEntry(key, value), AlterConfigOp.OpType.SET));
        }
      });
      for (String key : overridden.keySet()) {
        if (!topic.config().containsKey(key) && !THROTTLES.contains(key)) {
          changes.add(new AlterConfigOp(new ConfigEntry(key, ""), AlterConfigOp.OpType.DELETE));
        }
      }
      if (!changes.isEmpty()) {
        step(pass, "update " + keys(changes) + " of topic " + name, () -> admin.incrementalAlterConfigs(Map.of(resource, changes)).all().get());
      }
    }
    if (!pass.refused.equals(refused)) {
      pass.refused.forEach((name, reason) -> log("Topic " + name + " is refused: " + reason));
      refused = pass.refused;
    }
    // The described replicas can include those of a move that has ended since.
    if (registry != null && pass.failed == 0 && moving.isEmpty() && existing.size() == declaration.topics().size()) {
      expand(pass, described);
    }
  }

  private static Set<String> moving(Admin admin) throws ExecutionException, InterruptedException {
    return admin.listPartitionReassignments().reassignments().get().keySet().stream().map(TopicPartition::topic).collect(Collectors.toSet());
  }

  // Move only to brokers admitted by this expansion. An operator can
  // drain an older broker without this pass filling it again.
  private void expand(Pass pass, Map<String, TopicDescription> topics)
      throws IOException, ExecutionException, InterruptedException, Stop {
    JsonNode saved = JSON.readTree(registry.toFile());
    JsonNode value = saved.path("value");
    if (!value.has("rebalance")) return;
    int first = value.path("rebalance").asInt();
    int last = value.path("members").size();
    if (saved.path("version").asInt() != 1 || value.path("version").asInt() != 2
        || !clusterId.equals(value.path("clusterId").asText()) || first <= value.path("controllers").asInt()
        || first > last || !saved.path("revision").isIntegralNumber()) {
      throw new IOException("Invalid Kafka expansion record");
    }
    Admin client = admin();
    var cluster = client.describeCluster(new DescribeClusterOptions().includeFencedBrokers(true));
    if (!clusterId.equals(cluster.clusterId().get()) || !client.listPartitionReassignments().reassignments().get().isEmpty()) return;
    Map<Integer, Node> brokers = new TreeMap<>();
    for (Node node : cluster.nodes().get()) {
      if (node.isFenced() || node.id() > last) return;
      brokers.put(node.id(), node);
    }
    for (int id = first; id <= last; id++) if (!brokers.containsKey(id)) return;

    // Keep each topic's replication factor and rack diversity. Submit a
    // bounded batch, then plan again from Kafka's actual in-sync replicas.
    Map<TopicPartition, Optional<NewPartitionReassignment>> moves = new LinkedHashMap<>();
    for (String name : declaration.topics().keySet()) {
      TopicDescription topic = topics.get(name);
      if (topic.isInternal() || pass.refused.containsKey(name)) continue;
      if (topic.partitions().size() != declaration.topics().get(name).partitions()) return;
      Map<Integer, Integer> load = new TreeMap<>();
      for (int id : brokers.keySet()) load.put(id, 0);
      Map<Integer, Integer> preferred = new HashMap<>(load);
      for (TopicPartitionInfo p : topic.partitions()) {
        if (p.leader() == null || !p.isr().containsAll(p.replicas())) return;
        for (Node node : p.replicas()) {
          if (!brokers.containsKey(node.id())) return;
          load.merge(node.id(), 1, Integer::sum);
        }
        preferred.merge(p.replicas().get(0).id(), 1, Integer::sum);
      }
      for (TopicPartitionInfo p : topic.partitions()) {
        List<Integer> ids = p.replicas().stream().map(Node::id).collect(Collectors.toCollection(ArrayList::new));
        Set<String> racks = ids.stream().map(i -> brokers.get(i).rack()).collect(Collectors.toSet());
        int difference = 1, leadGain = 0, source = -1, destination = -1;
        for (int target = first; target <= last; target++) {
          if (ids.contains(target)) continue;
          for (int old : ids) {
            int gap = load.get(old) - load.get(target);
            // The first replica is the preferred leader. Avoid putting
            // every moved partition's leadership on the new broker.
            int gain = ids.get(0) == old ? preferred.get(old) - preferred.get(target) - 1 : 0;
            if (gap <= 1 || gap < difference || (gap == difference && gain <= leadGain)) continue;
            Set<String> remaining = new HashSet<>();
            for (int id : ids) remaining.add(brokers.get(id == old ? target : id).rack());
            if (remaining.size() < racks.size()) continue;
            source = old;
            destination = target;
            difference = gap;
            leadGain = gain;
          }
        }
        if (source == -1) continue;
        if (ids.get(0) == source) {
          preferred.merge(source, -1, Integer::sum);
          preferred.merge(destination, 1, Integer::sum);
        }
        ids.set(ids.indexOf(source), destination);
        load.merge(source, -1, Integer::sum);
        load.merge(destination, 1, Integer::sum);
        moves.put(new TopicPartition(name, p.partition()), Optional.of(new NewPartitionReassignment(ids)));
        if (moves.size() == 16) break;
      }
      if (moves.size() == 16) break;
    }
    if (!saved.equals(JSON.readTree(registry.toFile()))) return;
    if (!moves.isEmpty()) {
      step(pass, "redistribute " + moves.size() + " partitions to new brokers",
          () -> client.alterPartitionReassignments(moves).all().get());
    } else {
      mayWrite();
      String key = registry.getFileName().toString().replaceFirst("\\.json$", "");
      Path directory = Path.of(System.getenv("RUNTIME_DIRECTORY").split(":", 2)[0], "acknowledged", key);
      Path done = Files.createDirectories(directory).resolve(saved.get("revision").asText());
      Files.deleteIfExists(done);
      Files.createFile(done);
    }
  }

  private void acls(Pass pass) throws Stop, IOException, ExecutionException, InterruptedException {
    Admin admin = admin();
    Set<AclBinding> present = new HashSet<>(admin.describeAcls(AclBindingFilter.ANY).values().get());
    List<AclBinding> missing = declaration.acls().stream().filter(acl -> !present.contains(acl)).toList();
    List<AclBinding> undeclared = present.stream().filter(acl -> !declaration.acls().contains(acl)).toList();
    if (!missing.isEmpty()) {
      if (!step(pass, "add " + missing.size() + " ACL bindings: " + missing, () -> admin.createAcls(missing).all().get())) {
        return;
      }
    }
    if (!undeclared.isEmpty()) {
      step(pass, "remove " + undeclared.size() + " ACL bindings: " + undeclared, () ->
          admin.deleteAcls(undeclared.stream().map(AclBinding::toFilter).toList()).all().get());
    }
  }

  private interface Step {
    void run() throws ExecutionException, InterruptedException;
  }

  private boolean step(Pass pass, String what, Step step) throws Stop, InterruptedException {
    mayWrite();
    log("Kafka: " + what);
    try {
      step.run();
      return true;
    } catch (ExecutionException e) {
      pass.failed++;
      log("Kafka: " + what + ": " + cause(e));
      return false;
    }
  }

  // Kafka reports the parsed value: 0.5 for 0.500000, and a list without spaces.
  private static String reported(String key, String value) {
    ConfigDef.Type type = LogConfig.configType(key).orElseThrow();
    return ConfigDef.convertToString(ConfigDef.parseType(key, value, type), type);
  }

  private static String keys(Collection<AlterConfigOp> ops) {
    return ops.stream().map(op -> op.configEntry().name()).collect(Collectors.joining(", "));
  }

  private static String cause(Exception e) {
    Throwable cause = e instanceof ExecutionException && e.getCause() != null ? e.getCause() : e;
    return cause.getClass().getSimpleName() + ": " + cause.getMessage();
  }

  private static void log(String line) {
    System.err.println(line);
  }

  // Replaced at once, for the collector's copies.
  private void write(boolean holder, boolean current, long applied, Pass pass) {
    Map<String, String> lines = new LinkedHashMap<>();
    lines.put("idr_kafka_access_holder", holder ? "1" : "0");
    lines.put("idr_kafka_access_current", current ? "1" : "0");
    lines.put("idr_kafka_access_applied_time_seconds", Long.toString(applied));
    lines.put("idr_kafka_access_failed_steps", Integer.toString(pass == null ? 0 : pass.failed));
    StringBuilder text = new StringBuilder();
    lines.forEach((name, value) -> text.append("# TYPE ").append(name).append(" gauge\n").append(name).append(' ').append(value).append('\n'));
    text.append("# TYPE idr_kafka_access_topic_refused gauge\n");
    if (pass != null) {
      pass.refused.keySet().forEach(name -> text.append("idr_kafka_access_topic_refused{topic=\"").append(name).append("\"} 1\n"));
    }
    try {
      Path partial = metrics.resolveSibling(metrics.getFileName() + ".new");
      Files.writeString(partial, text);
      Files.move(partial, metrics, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
    } catch (IOException e) {
      log("Cannot write the metrics: " + e.getMessage());
    }
  }
}
