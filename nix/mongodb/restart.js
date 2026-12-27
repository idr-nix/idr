// Mesh registrations can expire while the missing members still vote.
// Ask MongoDB for both thresholds, which differ with arbiters.
const {me, setName, arbiterOnly, isWritablePrimary, hosts} = db.hello();
// Outside a set there is no quorum to lose, and may be no login yet.
if (!setName) quit();
if (arbiterOnly) {
  // It stores no logins. Ask a data member, which sees the same set.
  let asked;
  for (const host of hosts) {
    try {
      const member = connect("mongodb://" + host + "/admin?directConnection=true&serverSelectionTimeoutMS=2000");
      const state = member.hello();
      if (state.isWritablePrimary || state.secondary) {
        asked = member;
        break;
      }
    } catch {}
  }
  if (!asked) {
    // The localhost exception still grants the status. A data member whose
    // heartbeats arrive can need this vote, even if it takes no connection.
    if (rs.status().members.some(m => hosts.includes(m.name) && Date.now() - m.lastHeartbeatRecv < 30000)) {
      throw Error("No data member answers");
    }
    quit();
  }
  db = asked;
}
load(process.env.IDR_MONGO_LOGIN);
const config = rs.conf();
const status = rs.status();
if (config.members.length > 1) {
  const remaining = status.members.filter(m =>
    m.name !== me && m.health === 1 &&
    config.members.some(c => c._id === m._id && c.votes === 1 && !c.newlyAdded)
  );
  const data = remaining.filter(m => ["PRIMARY", "SECONDARY"].includes(m.stateStr));
  const arbiters = remaining.filter(m => m.stateStr === "ARBITER");
  // A set whose data members are no more than a majority of its voters, such
  // as two and an arbiter, keeps no write majority through any restart. Ask
  // for no more than all of the other members can give.
  const others = config.members.filter(c => c.host !== me);
  const voters = others.filter(c => c.votes === 1);
  const writers = voters.filter(c => !c.arbiterOnly);
  // Without a successor the set has no primary until this one returns.
  const successor = others.some(c => c.priority > 0);
  const lossy = writers.length < status.writeMajorityCount || isWritablePrimary && !successor;
  const votes = lossy ? voters.length : Math.min(status.majorityVoteCount, voters.length);
  if (!((arbiterOnly || data.length >= Math.min(status.writeMajorityCount, writers.length)) &&
        data.length + arbiters.length >= votes)) {
    throw Error("Restart would lose the election or write quorum");
  }
  // Without force MongoDB waits for an electable secondary to catch up.
  if (isWritablePrimary && successor) {
    db.adminCommand({replSetStepDown: 60, secondaryCatchUpPeriodSecs: 30});
  }
}
