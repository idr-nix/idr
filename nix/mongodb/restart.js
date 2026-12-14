// Mesh registrations can expire while the missing members still vote.
// Ask MongoDB for both thresholds, which differ with arbiters.
const config = rs.conf();
const status = rs.status();
if (config.members.length > 1) {
  const remaining = status.members.filter(m =>
    !m.self && m.health === 1 &&
    config.members.some(c => c._id === m._id && c.votes === 1 && !c.newlyAdded)
  );
  const data = remaining.filter(m => ["PRIMARY", "SECONDARY"].includes(m.stateStr));
  const arbiters = remaining.filter(m => m.stateStr === "ARBITER");
  if (!(data.length >= status.writeMajorityCount &&
        data.length + arbiters.length >= status.majorityVoteCount)) {
    throw Error("Restart would lose the election or write quorum");
  }
  // Without force MongoDB waits for an electable secondary to catch up.
  if (db.hello().isWritablePrimary) db.adminCommand({replSetStepDown: 60, secondaryCatchUpPeriodSecs: 30});
}
