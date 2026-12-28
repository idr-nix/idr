const fs = require("fs");
const read = path => JSON.parse(fs.readFileSync(path, "utf8"));
const plan = read(process.env.IDR_MONGO_PLAN);
const mesh = path => {
  const record = read("/run/idr-mesh/" + path + ".json");
  if (record.version !== 1) throw Error("Unsupported mesh record");
  return record;
};
const check = plan.id ? JSON.parse(process.env.IDR_MONGO_CHECK) : null;
let generation;
function current() {
  // The local apply unit restarts on a changed plan or credential. Its
  // invocation ID stays constant across recurring checks for drift.
  if (!check) return process.env.INVOCATION_ID;
  if (plan.router) {
    const lease = mesh("leases/mongodb-apply");
    if (!lease.held || Date.now() >= lease.until * 1000) quit();
  }
  const result = require("child_process").execFileSync(check[0], [...check.slice(1), "--json"]);
  const observed = JSON.parse(result.toString()).generation;
  if (generation !== undefined && generation !== observed) quit();
  return observed;
}
const own = plan.replicaSet ? mesh("host/instance").state : null;
const host = name => name + "." + plan.id + ".mesh:" + plan.port;
// A member is registered before its machine proposes newer memberSettings,
// which count on admission alone. Its health check fails only later.
const waiting = () => [...new Set(mesh("peers/" + plan.id).members
  .filter(m => m.name && m.name !== own && m.registered !== false && m.checks?.mongodb === "fail").map(m => m.name))].sort();
function member(name, votes) {
  return {
    host: host(name),
    ...(votes >= 7 ? { votes: 0, priority: 0 } : {}),
    ...plan.memberSettings[name],
  };
}
const hello = db.hello();
if (plan.replicaSet && !hello.setName) {
  // The mesh can publish the founder and peer list after mongod starts.
  // A later reconciliation can initiate once both records are present.
  let founder, candidates;
  try {
    founder = mesh("shared/" + plan.id + "/mongodb-founder").value;
    candidates = [own, ...waiting()];
  } catch (error) {
    if (error.code === "ENOENT") quit();
    throw error;
  }
  if (founder !== own) quit();
  if (candidates.length < plan.initialMembers) quit();
  current();
  // Only the persistent founder can initiate.
  rs.initiate({...plan.replicaConfig, _id: plan.replicaSet,
    ...(plan.configServer ? {configsvr: true} : {}),
    members: candidates.slice(0, plan.initialMembers).map((name, i) => ({_id: i, ...member(name, i)}))});
  quit();
}
if (!hello.isWritablePrimary) quit();
generation = current();
try {
  db.auth("idr", plan.adminPassword);
} catch (error) {
  if (error.code !== 18) throw error;
  if (plan.previousAdminPassword) {
    db.auth("idr", plan.previousAdminPassword);
    current();
    db.changeUserPassword("idr", plan.adminPassword);
  } else {
    db.createUser({user: "idr", pwd: plan.adminPassword, roles: ["root"]});
  }
  if (check) quit();
  db.auth("idr", plan.adminPassword);
}
// Revocations must still run when a new member or shard is unreachable.
const managed = "idr-" + (plan.id ?? "local");
const existing = new Map(db.getUsers().users.map(u => [u.user, u]));
function expired(grant) {
  return grant.expires !== undefined && (Date.now() >= grant.expires * 1000 ||
    grant.password === plan.users[grant.currentUser]?.password ||
    grant.password === plan.users[grant.nextUser]?.password);
}
for (const user of existing.values()) {
  if (user.customData?.managed === managed && (!Object.hasOwn(plan.users, user.user) || expired(plan.users[user.user]))) {
    current();
    db.dropUser(user.user);
  }
}
if (plan.replicaSet) {
  const config = rs.conf();
  const missing = waiting().find(name => !config.members.some(m => m.host === host(name)));
  if (missing && !config.members.some(m => m.newlyAdded)) {
    current();
    const voters = config.members.filter(m => m.votes);
    const added = member(missing, voters.length);
    const {arbiterOnly, votes = 1, priority = 1} = added;
    if (voters.length === 2 && voters.some(m => m.arbiterOnly) && !arbiterOnly && votes && priority) {
      // MongoDB refuses to add an electable member to a primary and an arbiter in one step.
      rs.add({...added, priority: 0});
      // A concurrent reconfiguration, such as MongoDB's own once the member has
      // synced, makes the second step fail, and later passes skip the member.
      for (let tries = 30; ; tries--) {
        try {
          const next = rs.conf();
          next.version++;
          next.members.find(m => m.host === added.host).priority = priority;
          db.adminCommand({replSetReconfig: next});
          break;
        } catch (error) {
          if (!tries) throw error;
          sleep(1000);
        }
      }
    } else {
      rs.add(added);
    }
    quit();
  }
}
if (plan.router) {
  const catalog = db.getSiblingDB("config");
  const topology = plan.sharding;
  function apply(command) {
    current();
    db.adminCommand(command);
  }
  const registered = db.adminCommand({listShards: 1}).shards;
  for (const [name, shard] of Object.entries(topology.shards ?? {})) {
    const old = registered.find(s => s._id === name);
    if (!old) apply({addShard: shard.connection, name});
    else if (old.host.split("/")[0] !== shard.connection.split("/")[0])
      throw Error("Shard identity differs for " + name);
    for (const zone of shard.zones ?? []) {
      if (!catalog.shards.findOne({_id: name, tags: zone}))
        apply({addShardToZone: name, zone});
    }
  }

  // BSON key order is significant. Rebuild the bounds in shard-key order
  // because Nix sorts attribute names.
  for (const [database, spec] of Object.entries(topology.databases ?? {})) {
    const before = catalog.databases.findOne({_id: database});
    if (!before) apply({enableSharding: database, primaryShard: spec.primaryShard});
    else if (spec.primaryShard && before.primary !== spec.primaryShard)
      print("Placement differs for " + database + ". Review movePrimary.");
    for (const [name, collection] of Object.entries(spec.collections ?? {})) {
      const ns = database + "." + name;
      const key = Object.assign({}, ...collection.shardKey);
      const bound = values => Object.fromEntries(Object.keys(key).map(field =>
        [field, EJSON.deserialize(values[field])]));
      const existing = catalog.collections.findOne({_id: ns});
      if (existing && !existing.unsplittable) {
        if (JSON.stringify(existing.key) !== JSON.stringify(key))
          print("Shard key differs for " + ns + ". Review reshardCollection.");
        const zones = catalog.tags.find({ns}).toArray();
        if (zones.length !== (collection.zones ?? []).length ||
            (collection.zones ?? []).some(range => !catalog.tags.findOne({
              ns, tag: range.zone, min: bound(range.min), max: bound(range.max)
            }))) print("Zones differ for " + ns + ". Review updateZoneKeyRange.");
        continue;
      }
      const data = db.getSiblingDB(database).getCollection(name);
      if (data.findOne() !== null) {
        print("Existing data in " + ns + ". Review the index and run shardCollection.");
        continue;
      }
      for (const range of collection.zones ?? []) {
        const min = bound(range.min), max = bound(range.max);
        if (!catalog.tags.findOne({ns, min, max, tag: range.zone}))
          apply({updateZoneKeyRange: ns, min, max, zone: range.zone});
      }
      apply({shardCollection: ns, ...collection.options, key});
    }
  }
}
if (plan.pbm && !db.getRole("idr-pbm")) {
  current();
  db.createRole({role: "idr-pbm", privileges: [
    {resource: {anyResource: true}, actions: ["anyAction"]}
  ], roles: []});
}
for (const [user, grant] of Object.entries(plan.users)) {
  if (expired(grant)) continue;
  const before = existing.get(user);
  if (before && before.customData?.managed !== managed) throw Error("Unmanaged login " + user);
  const roles = grant.roles.map(r => typeof r === "string" ? {role:r, db:"admin"} : r);
  const replace = !before || generation !== before.customData.generation;
  if (!replace && roles.length === before.roles.length &&
      roles.every(r => before.roles.some(b => b.role === r.role && b.db === r.db))) continue;

  current();
  if (expired(grant)) continue;
  const update = replace ? {roles, pwd: grant.password, customData: {managed, generation}} : {roles};
  if (!before) db.createUser({user, ...update});
  else db.updateUser(user, update);
}
